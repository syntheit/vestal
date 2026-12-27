// Animated backgrounds. One shared WebGL2 context renders every surface into
// a small offscreen target and copies it to the surface's 2D canvas, so a page
// with dozens of mounts (the gallery) stays under the browser's context limit.
// One requestAnimationFrame loop drives all of them, and runs only while one
// moves; surfaces off screen (IntersectionObserver, or the host's word), set
// still, or under `prefers-reduced-motion` don't animate.
//
// Each background is `<shaderBase><name>.glsl` after `<shaderBase>common.glsl`
// (Resources/shaders/ in the repo): a body
// that defines `vec4 background()` with the uniforms `resolution`, `time`, `p`
// and `c0`...`c3`. They get the model's `theme.backgroundParams`, or demo values
// (`sky` follows the viewer's clock). A file that is missing or does not compile
// leaves a still gradient. `blur` and `none` draw nothing here: the mount paints
// the solid base for `blur` and leaves `none` transparent.

const VERTEX = `#version 300 es
in vec2 p; out vec2 uv; void main() { uv = p * 0.5 + 0.5; gl_Position = vec4(p, 0.0, 1.0); }`;

const SOLID = new Set(["blur", "none", "solid"]);
const T0 = 14; // a pleasant phase of the ribbons for the first frame

/** The URL of a shader file; pure, for tests. */
export function shaderUrl(base, name) {
  return `${base}${encodeURIComponent(name)}.glsl`;
}

const shaderFile = (name) => (name === "artmesh" ? "mesh" : name);

const hexRGB = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255);

/** Keyframes of `sky` (hour, overhead, horizon, sun or moon): the same table
 *  as `Backgrounds.skyKeys` in VestalCore. */
export const SKY_KEYS = [
  [0, "#04060d", "#0d1428", "#cfd6ff"], [5, "#05070f", "#141b33", "#cfd6ff"], [6.5, "#1a2350", "#b0674f", "#ffcf8a"],
  [8.5, "#1d3f78", "#6b8fb8", "#fff2c8"], [13, "#1b4a8a", "#6a98c8", "#ffffff"], [17, "#1f3c74", "#a07a5e", "#ffe0a0"],
  [19, "#231c48", "#c0603e", "#ffb070"], [20.5, "#0a0d1e", "#22203f", "#cfd6ff"], [24, "#04060d", "#0d1428", "#cfd6ff"],
];

/** The sky at `hour` (0 to 24, local time); port of `Backgrounds.sky(hour:)`. */
export function skyAt(rawHour) {
  const hour = Math.min(Math.max(Number.isFinite(rawHour) ? rawHour : 12, 0), 24);
  let i = 0;
  while (i < SKY_KEYS.length - 2 && SKY_KEYS[i + 1][0] <= hour) i++;
  const a = SKY_KEYS[i], b = SKY_KEYS[i + 1];
  const f = Math.min(Math.max((hour - a[0]) / (b[0] - a[0]), 0), 1);
  const mix = (k) => { const u = hexRGB(a[k]), v = hexRGB(b[k]); return u.map((x, j) => x + (v[j] - x) * f); };
  const elevation = Math.sin((hour - 6.25) / 12.75 * Math.PI);
  return {
    top: mix(1), horizon: mix(2), sun: mix(3),
    x: Math.min(Math.max((hour - 6.25) / 12.75, 0), 1) * 0.8 + 0.1,
    y: 0.06 + 0.88 * elevation,
    stars: Math.min(Math.max(-elevation * 3, 0), 1),
  };
}

/** Hours into the viewer's local day, minutes as the fraction. */
export function localHour(date = new Date()) {
  return date.getHours() + date.getMinutes() / 60 + date.getSeconds() / 3600;
}

const MESH_COLORS = ["#1e2a62", "#4a2a72", "#164f5c", "#5a2448"];
const ART_MESH_COLORS = ["#2a1e4f", "#6a2f63", "#a0504a", "#b07a4a"];
const CONDITIONS = ["clear", "rain", "snow", "storm"];

/** Four colors from `colors` (repeated to fill), else from `fallback`. */
function fourColors(colors, fallback) {
  const source = colors && colors.length ? colors : fallback;
  return [0, 1, 2, 3].map((i) => hexRGB(source[i % source.length]));
}

/** The uniforms of a library background and how fast its time runs; port of
 *  `Backgrounds.uniforms`. `params` is `theme.backgroundParams`; without its
 *  `load` or `condition` the web shows a demo value. */
export function libraryUniforms(name, params = null, hour = localHour()) {
  const u = { p: [0, 0, 0, 0], c: [[0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0]], timeScale: 1 };
  switch (name) {
    case "mesh": u.p[0] = 0.74; u.c = fourColors(params?.colors, MESH_COLORS); break;
    case "artmesh": u.p[0] = 0.78; u.c = fourColors(params?.colors, ART_MESH_COLORS); break;
    case "load":
      u.p[0] = Math.min(Math.max(params?.load ?? 0.55, 0), 1);
      u.timeScale = 0.5 + 3.2 * u.p[0];
      break;
    case "weather": u.p[0] = Math.max(CONDITIONS.indexOf(params?.condition ?? "rain"), 0); break;
    case "sky": {
      const k = skyAt(hour);
      u.p = [k.x, k.y, k.stars, 0.78];
      u.c = [k.top, k.horizon, k.sun, [0, 0, 0]];
    }
  }
  return u;
}

/** The fragment source of a library background. */
export function librarySource(common, body) {
  return `#version 300 es\nprecision highp float;\n${common}\n${body}\nout vec4 o;\nvoid main() { o = background(); }\n`;
}

const sources = new Map(); // "base|name" -> Promise<string>, "" when a file is missing

function loadSource(base, name) {
  const key = `${base}|${name}`;
  if (!sources.has(key)) {
    const text = (n) => fetch(shaderUrl(base, n)).then((r) => (r.ok ? r.text() : ""));
    sources.set(key, Promise.all([text("common"), text(shaderFile(name))])
      .then(([common, body]) => (common && body ? librarySource(common, body) : ""))
      .catch(() => ""));
  }
  return sources.get(key);
}

// MARK: - Shared GL

const surfaces = new Set();
let gl = null, glCanvas = null, buffer = null, glFailed = false, looping = false, last = 0;
const programs = new Map(); // source -> { program, uniforms } | null

const reducedQuery = typeof matchMedia === "function" ? matchMedia("(prefers-reduced-motion: reduce)") : null;
const reduced = () => !!(reducedQuery && reducedQuery.matches);

function initGL() {
  if (gl || glFailed) return !!gl;
  try {
    glCanvas = document.createElement("canvas");
    glCanvas.width = 64; glCanvas.height = 64;
    gl = glCanvas.getContext("webgl2", { alpha: true, premultipliedAlpha: true, preserveDrawingBuffer: true, antialias: false });
  } catch (e) { gl = null; }
  if (!gl) { glFailed = true; return false; }
  buffer = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  return true;
}

function program(source) {
  if (programs.has(source)) return programs.get(source);
  const compile = (type, src) => {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) { console.warn("vestal shader:", gl.getShaderInfoLog(sh)); return null; }
    return sh;
  };
  const v = compile(gl.VERTEX_SHADER, VERTEX), f = compile(gl.FRAGMENT_SHADER, source);
  let entry = null;
  if (v && f) {
    const p = gl.createProgram();
    gl.attachShader(p, v); gl.attachShader(p, f);
    gl.bindAttribLocation(p, 0, "p");
    gl.linkProgram(p);
    if (gl.getProgramParameter(p, gl.LINK_STATUS)) {
      const at = (n) => gl.getUniformLocation(p, n);
      entry = { p, u: { resolution: at("resolution"), time: at("time"), p: at("p"),
        c: [at("c0"), at("c1"), at("c2"), at("c3")] } };
    } else console.warn("vestal shader:", gl.getProgramInfoLog(p));
  }
  programs.set(source, entry);
  return entry;
}

function draw(s) {
  const c = s.canvas;
  const cw = c.clientWidth, ch = c.clientHeight;
  if (cw < 2 || ch < 2 || s.source === null) return;
  const dpr = Math.min(globalThis.devicePixelRatio || 1, 2);
  const w = Math.max(16, Math.min(900, Math.round(cw * s.res * dpr)));
  const h = Math.max(10, Math.round(w * ch / cw));
  if (c.width !== w || c.height !== h) { c.width = w; c.height = h; }
  const prog = s.source && initGL() ? program(s.source) : null;
  if (!prog) { fallback(s, w, h); return; }
  if (glCanvas.width < w || glCanvas.height < h) {
    glCanvas.width = Math.max(glCanvas.width, w);
    glCanvas.height = Math.max(glCanvas.height, h);
  }
  gl.viewport(0, 0, w, h);
  gl.disable(gl.BLEND);
  gl.clearColor(0, 0, 0, 0);
  gl.clear(gl.COLOR_BUFFER_BIT);
  gl.useProgram(prog.p);
  gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  gl.uniform2f(prog.u.resolution, w, h);
  gl.uniform1f(prog.u.time, s.t);
  const lib = libraryUniforms(s.name, s.params);
  gl.uniform4f(prog.u.p, ...lib.p);
  prog.u.c.forEach((loc, i) => { if (loc) gl.uniform3f(loc, ...lib.c[i]); });
  gl.drawArrays(gl.TRIANGLES, 0, 3);
  s.ctx.clearRect(0, 0, w, h);
  s.ctx.drawImage(glCanvas, 0, glCanvas.height - h, w, h, 0, 0, w, h);
}

// Without WebGL2 or the shader: the aurora's ribbons as soft gradients at the top and bottom.
function fallback(s, w, h) {
  const g = s.ctx.createLinearGradient(0, 0, 0, h);
  g.addColorStop(0, "rgba(186,153,247,.35)"); g.addColorStop(0.25, "rgba(186,153,247,0)");
  g.addColorStop(0.75, "rgba(122,161,247,0)"); g.addColorStop(1, "rgba(122,161,247,.35)");
  s.ctx.clearRect(0, 0, w, h);
  s.ctx.fillStyle = g;
  s.ctx.fillRect(0, 0, w, h);
}

// A surface moves while it is on screen, may animate, and the page shows.
const moving = (s) => s.visible && s.animate && s.source && !reduced();

function tick(now) {
  // The loop runs only while some surface moves: a page of still frames
  // asks for no frames at all.
  let any = false;
  for (const s of surfaces) if (moving(s)) { any = true; break; }
  if (!any || document.hidden) { looping = false; return; }
  requestAnimationFrame(tick);
  if (now - last < 31) return; // ~30 fps is plenty for slow backgrounds
  const dt = Math.min(0.1, (now - last) / 1000 || 0);
  last = now;
  for (const s of surfaces) {
    if (!moving(s)) continue;
    s.t += dt * libraryUniforms(s.name, s.params).timeScale;
    draw(s);
  }
}

function ensureLoop() {
  if (looping || typeof requestAnimationFrame !== "function" || (typeof document !== "undefined" && document.hidden)) return;
  looping = true;
  last = performance.now();
  requestAnimationFrame(tick);
}

if (typeof document !== "undefined" && document.addEventListener) {
  document.addEventListener("visibilitychange", () => { if (!document.hidden) ensureLoop(); });
}
if (reducedQuery && reducedQuery.addEventListener) reducedQuery.addEventListener("change", () => ensureLoop());

const io = typeof IntersectionObserver === "function"
  ? new IntersectionObserver((entries) => {
    for (const e of entries) {
      const s = e.target.__vestalBg;
      if (!s) continue;
      s.visible = e.isIntersecting;
      if (s.visible) { draw(s); ensureLoop(); }
    }
  }, { rootMargin: "120px" })
  : null;

/** Starts loading a background's shader, so a later `set` draws at once. */
export function preloadBackground(name, shaderBase = "../../Resources/shaders/") {
  if (name && !SOLID.has(name)) loadSource(shaderBase, name);
}

// MARK: - Public

/**
 * Attaches a background to `canvas` (which fills its container). `name` is
 * `blur`, `none` or the name of a shader file. By default the surface watches
 * `observe` and moves while it is on screen; with `observe: null` the host
 * says so with `setVisible`. With `animate: false` it draws one still frame.
 * `params` is the model's `theme.backgroundParams`.
 * Returns { set(name, params), setVisible(on), setAnimate(on), destroy() }.
 */
export function attachBackground(canvas, name, { params = null, shaderBase = "../../Resources/shaders/", observe = canvas, visible = true, animate = true } = {}) {
  const watch = observe && io ? observe : null;
  const s = {
    canvas, ctx: canvas.getContext("2d"), t: T0, visible: watch ? false : (observe ? true : !!visible), animate: !!animate, res: 0.35,
    name: null, params, source: null, token: 0, host: observe,
  };
  if (watch) { watch.__vestalBg = s; io.observe(watch); }
  surfaces.add(s);

  function set(next, nextParams) {
    s.params = nextParams;
    if (next === s.name) { draw(s); return; }
    const token = ++s.token;
    s.source = null;
    s.name = next;
    s.ctx.clearRect(0, 0, canvas.width, canvas.height);
    if (SOLID.has(next) || !next) return;
    s.res = next === "aurora" ? 0.35 : 0.5;
    loadSource(shaderBase, next).then((src) => {
      if (token !== s.token) return;
      s.source = src;
      draw(s);
      ensureLoop();
    });
  }
  set(name, params);
  return {
    set,
    setVisible(on) {
      if (s.visible === !!on) return;
      s.visible = !!on;
      if (s.visible) { draw(s); ensureLoop(); }
    },
    setAnimate(on) {
      if (s.animate === !!on) return;
      s.animate = !!on;
      if (s.animate) ensureLoop();
    },
    destroy() {
      s.token++;
      surfaces.delete(s);
      if (watch) { io.unobserve(watch); delete watch.__vestalBg; }
    },
  };
}
