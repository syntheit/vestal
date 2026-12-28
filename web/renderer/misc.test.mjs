import test from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { makePalette, parseHex } from "./color.js";
import { keyName, showsDots } from "./pages.js";
import { fitLabel, visibleTicks, arcPath, barSVG, barsSVG, heatmapSVG, moonSVG, sparkSVG } from "./draw.js";
import { accessibility, syncNode } from "./dom.js";
import { fillDefaults } from "./nodes.js";
import { cssWeight, fontFamily } from "./text.js";
import { FONT_FILES, fontFaceCSS } from "./typefaces.js";
import { shaderUrl, librarySource, libraryUniforms } from "./backgrounds.js";

const node = (type, fields) => fillDefaults({ type, ...fields });

// MARK: colors

test("palette names, #hex, @alpha and unknown names", () => {
  const p = makePalette({ colors: { text: "#ffffffff", accent: "#7aa1f7ff", good: "green", green: "#73cf8fff" } });
  assert.equal(p.css("accent"), "rgba(122,161,247,1)");
  assert.equal(p.css("good"), "rgba(115,207,143,1)");
  assert.equal(p.css("accent@0.5"), "rgba(122,161,247,0.5)");
  assert.equal(p.css("#ff000080"), "rgba(255,0,0,0.502)");
  assert.equal(p.css("#f00"), "rgba(255,0,0,1)");
  assert.equal(p.css("nonsense"), "rgba(255,255,255,1)"); // draws as text
  assert.equal(p.css(null, "accent"), "rgba(122,161,247,1)");
  assert.equal(parseHex("#12345"), null);
});

// MARK: pages

test("dots show for two pages or more, unless turned off", () => {
  const pages = { items: [{ name: "a" }, { name: "b" }], index: 0 };
  assert.equal(showsDots(pages), true);
  assert.equal(showsDots({ ...pages, indicator: "none" }), false);
  assert.equal(showsDots({ items: [{ name: "a" }] }), false);
});

test("key names follow the key grammar", () => {
  const k = (key, mods = {}) => keyName({ key, shiftKey: false, metaKey: false, ctrlKey: false, altKey: false, ...mods });
  assert.equal(k("ArrowLeft"), "left");
  assert.equal(k("Tab", { shiftKey: true }), "shift+tab");
  assert.equal(k("H", { shiftKey: true }), "shift+h");
  assert.equal(k("!", { shiftKey: true }), "!");
  assert.equal(k(" "), "space");
  assert.equal(k("F5"), "f5");
  assert.equal(k("a", { altKey: true }), "alt+a");
  assert.equal(k("Shift"), null);
});

// MARK: drawing helpers

test("timeline labels: ellipsis cut and tick spacing", () => {
  const w = (s) => s.length * 5;
  assert.equal(fitLabel("Standup", 100, w), "Standup");
  assert.equal(fitLabel("Standup meeting", 50, w), "Standup m…");
  assert.equal(fitLabel("Standup", 4, w), null);
  const ticks = visibleTicks([{ at: 0, label: "9:00" }, { at: 0.05, label: "9:30" }, { at: 0.5, label: "12:00" }, { at: 1, label: "5pm" }], 200, w);
  assert.deepEqual(ticks.map((t) => t.label), ["9:00", "12:00", "5pm"]);
  assert.equal(ticks[0].left, 0);
  assert.equal(ticks[2].left, 200 - 15);
});

test("ring arcs start at the bottom gap and sweep clockwise", () => {
  const d = arcPath(10, 10, 5, Math.PI / 2, Math.PI);
  assert.match(d, /^M10 15A5 5 0 0 1 5 10$/);
  assert.match(arcPath(10, 10, 5, 0, 1.5 * Math.PI), /A5 5 0 1 1/);
});

test("bars and heatmap markup", () => {
  const env = { pal: makePalette({ colors: {} }) };
  const bars = barsSVG(node("bars", { values: [0, 0.5, 2], max: 1, colors: ["#ff0000ff", "#00ff00ff"] }), 30, 20, env);
  assert.equal((bars.match(/<rect/g) || []).length, 2); // the zero column draws nothing
  assert.match(bars, /height="10"/); // 0.5 of 20
  assert.match(bars, /height="20"/); // clamped
  const heat = heatmapSVG(node("heatmap", { cells: ["#ff0000ff", null], rows: 7 }), 8, 60, env);
  assert.equal((heat.match(/<rect/g) || []).length, 2);
});

test("bar: range fill, tick overhang and gradient", () => {
  const env = { pal: makePalette({ colors: { cyan: "#00ffffff", orange: "#ff8800ff" } }), px: 1 };
  const plain = barSVG(node("bar", { value: 0.5, color: "cyan" }), 100, 8, env);
  assert.equal((plain.match(/<rect/g) || []).length, 2);
  assert.doesNotMatch(plain, /gradient/i);
  const tick = barSVG(node("bar", { value: 0.5, tick: 0.25, tickOverhang: 3 }), 100, 8, env);
  assert.match(tick, /<rect x="24.25" y="-3" width="1.5" height="14"/);
  assert.match(barSVG(node("bar", { value: 0.5, tick: 0.25 }), 100, 8, env), /<rect x="24.25" y="0" width="1.5" height="8"/);
  const range = barSVG(node("bar", { start: 0.2, value: 0.6, gradient: ["cyan", "orange"] }), 100, 5, env);
  assert.match(range, /<linearGradient[^>]*x1="20"[^>]*x2="60"/);
  assert.match(range, /stop-color="rgba\(0,255,255,1\)"/);
  assert.match(range, /stop-color="rgba\(255,136,0,1\)"/);
  assert.match(range, /<rect x="20" y="0" width="40" height="5"[^>]*fill="url\(#vg\d+\)"/);
});

test("a spark's dot has its own color only at a place on the line", () => {
  const env = { pal: makePalette({ colors: {} }) };
  const dot = (fields) => sparkSVG(node("spark", { values: [0, 10], color: "good", dotColor: "warn", ...fields }), 100, 20, env).match(/<circle.*fill="([^"]*)"/)?.[1];
  assert.equal(dot({}), undefined);
  assert.equal(dot({ dot: true }), env.pal.css("good"));
  assert.equal(dot({ dotAt: 0.5 }), env.pal.css("warn"));
  assert.equal(dot({ dotAt: 0.5, dotColor: null }), env.pal.css("good"));
});

test("a moon sits in the middle of a wide box", () => {
  assert.match(moonSVG(node("moon", { phase: 0.38 }), 100, 22, { pal: makePalette({}) }), /^<g transform="translate\(39 0\)"><circle cx="11" cy="11" r="10"/);
});

// MARK: screen readers

test("clickable nodes are buttons and drawn ones pictures, named by their alt", () => {
  const a11y = (type, fields) => { const { role, "aria-label": label } = accessibility(node(type, fields)); return [role, label]; };
  const button = node("icon", { action: true, alt: "play" }), text = node("text", { text: "Docs" });
  assert.deepEqual(a11y("icon", { action: true, alt: "play" }), ["button", "play"]);
  assert.deepEqual(a11y("stack", { action: true, children: [text] }), ["button", null]); // its text names it
  assert.deepEqual(a11y("bars", { alt: "bars: 1, 2" }), ["img", "bars: 1, 2"]);
  assert.deepEqual(a11y("stack", { alt: "CPU 42%", children: [text] }), ["img", "CPU 42%"]);
  assert.deepEqual(a11y("stack", { alt: "Player", children: [text, button] }), ["group", "Player"]); // the button stays reachable
  assert.deepEqual(a11y("bar", {}), [null, null]);
  assert.deepEqual(a11y("text", { text: "Docs" }), [null, null]);
  assert.deepEqual(a11y("analog", { alt: "clock" }), [null, null]); // the face says the time too
  assert.deepEqual(a11y("hologram", { alt: "3D" }), [null, null]); // drawn as that text
});

test("role and name reach the element, and go when the node has none", () => {
  const element = () => ({
    style: {}, dataset: {}, children: [], attributes: {}, classList: { add() {}, remove() {} },
    setAttribute(name, value) { this.attributes[name] = value; }, removeAttribute(name) { delete this.attributes[name]; },
    appendChild(child) { this.children.push(child); }, insertBefore(child) { this.children.push(child); }, remove() {},
  });
  globalThis.document = { createElement: element, createElementNS: element };
  try {
    const sync = (n, el) => {
      const pal = makePalette({}), frames = new Map([[n, { x: 0, y: 0, w: 14, h: 14 }]]);
      return syncNode(n, { frames, pal, theme: {}, drawEnv: { pal, theme: {} } }, el);
    };
    const drawn = (el) => el.children[0].children[0].attributes["aria-hidden"];
    const icon = sync(node("icon", { id: "a", glyph: "x", action: true, alt: "play" }));
    assert.deepEqual(icon.attributes, { role: "button", "aria-label": "play" });
    assert.equal(drawn(icon), "true");
    assert.deepEqual(sync(node("icon", { id: "a", glyph: "x" }), icon).attributes, {});
    assert.equal(drawn(sync(node("spark", { id: "b", values: [1, 2] }))), "true");
    assert.equal(drawn(sync(node("analog", { id: "c", size: 14 }))), undefined); // its face has the name
  } finally {
    delete globalThis.document;
  }
});

// MARK: text and shaders

test("font weights round to hundreds and families keep the theme's first", () => {
  assert.equal(cssWeight(449), 400);
  assert.equal(cssWeight(450), 500);
  assert.equal(cssWeight(1000), 900);
  assert.match(fontFamily("mono", { fonts: { mono: "Fira Code" } }), /^"Fira Code", ui-monospace/);
  assert.match(fontFamily("sans", {}), /^-apple-system/);
  assert.match(fontFamily("rounded", {}), /SF Pro Rounded/);
});

test("shader files: a URL per name", () => {
  assert.equal(shaderUrl("assets/shaders/", "mesh"), "assets/shaders/mesh.glsl");
  assert.equal(shaderUrl("x/", "a b"), "x/a%20b.glsl");
});

test("library shaders: common header, body and an entry point", () => {
  const src = librarySource("uniform vec2 resolution;", "vec4 background() { return vec4(0.0); }");
  assert.match(src, /^#version 300 es\nprecision highp float;\nuniform vec2 resolution;/);
  assert.match(src, /void main\(\) \{ o = background\(\); \}/);
});

// MARK: background uniforms

test("backgrounds without the model's values get demo ones", () => {
  assert.equal(libraryUniforms("load").p[0], 0.55);
  assert.equal(libraryUniforms("weather").p[0], 1); // rain
});

// MARK: typefaces

test("display role and family names", () => {
  assert.match(fontFamily("display", { fonts: { display: "Instrument Serif" } }), /^"Instrument Serif", -apple-system/);
  assert.match(fontFamily("display", { fonts: { sans: "Inter" } }), /^Inter, -apple-system/); // falls back to sans
  assert.match(fontFamily("display", {}), /^-apple-system/);
  assert.match(fontFamily("Inter Tight", { fonts: { sans: "Inter" } }), /^"Inter Tight", Inter, -apple-system/);
});

test("every bundled font file exists and has a rule", () => {
  const base = new URL("../../Resources/fonts/", import.meta.url);
  for (const [family, file] of FONT_FILES) assert.ok(existsSync(fileURLToPath(new URL(file, base))), `${family}: ${file}`);
  const css = fontFaceCSS("/assets/fonts/");
  assert.match(css, /font-family:"Inter Tight";src:url\("\/assets\/fonts\/inter-tight\/InterTight-Variable.ttf"\)/);
  assert.equal(css.split("@font-face").length - 1, FONT_FILES.length);
  assert.match(fontFaceCSS("/f/", true), /src:url\("\/f\/geist\/Geist-Variable\.woff2"\) format\("woff2"\)/);
  assert.doesNotMatch(fontFaceCSS("/f/", true, ["Geist"]), /family:"Geist";/);
});
