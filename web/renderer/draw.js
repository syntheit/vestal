// The drawn node types (bar, ring, spark, divider, bars, stackedBar, heatmap,
// timeline) as SVG markup, after the SwiftUI renderer's Canvas code
// (Sources/VestalMac/Render/RenderNodeView.swift, RenderCharts.swift). Pure:
// strings in, strings out.
//
// `env` supplies { pal, px, theme, textWidth(node, text) }: `pal.css(spec,
// fallback)` / `pal.rgba(...)` resolve colors, `px` is device pixels per point
// (segment widths snap to it), `textWidth` measures a label for the timeline.

import { heatmapPosition } from "./layout.js";
import { cssColor, withAlpha } from "./color.js";
import { fontShorthand } from "./text.js";
import { analogSVG, matrixLayout, ringGeometry, ringMarksSVG } from "./clock.js";

const f = (n) => Math.round(n * 1000) / 1000;
const clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi);
export const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

const rect = (x, y, w, h, r, fill) =>
  `<rect x="${f(x)}" y="${f(y)}" width="${f(w)}" height="${f(h)}" rx="${f(r)}" ry="${f(r)}" fill="${fill}"/>`;

let clipSerial = 0;

// MARK: - bar

export function barSVG(n, w, h, env) {
  const { pal, px } = env;
  const color = pal.css(n.color, "accent");
  const track = n.trackColor ? pal.css(n.trackColor) : cssColor(withAlpha(pal.rgba(n.color, "accent"), 0.15));
  const overlay = n.overlayColor ? pal.css(n.overlayColor) : "rgba(255,255,255,0.2)";
  const radius = Math.min(n.radius, h / 2);
  const seg = (fraction, c, from = 0) => {
    const v = clamp(fraction, 0, 1);
    if (!(v > from)) return "";
    const x = from > 0 ? Math.round(w * from * px) / px : 0;
    return rect(x, 0, Math.round(w * v * px) / px - x, h, radius, c);
  };
  // The fill's colors run left to right across the fill itself.
  let fill = color, defs = "";
  const stops = Array.isArray(n.gradient) && n.gradient.length >= 2 ? n.gradient : null;
  if (stops) {
    const id = `vg${++clipSerial}`;
    const x0 = n.start > 0 ? Math.round(w * n.start * px) / px : 0;
    const x1 = Math.round(w * clamp(n.value, 0, 1) * px) / px;
    defs = `<defs><linearGradient id="${id}" gradientUnits="userSpaceOnUse" x1="${f(x0)}" y1="0" x2="${f(Math.max(x1, x0 + 0.001))}" y2="0">`
      + stops.map((c, i) => `<stop offset="${f(i / (stops.length - 1))}" stop-color="${pal.css(c)}"/>`).join("") + "</linearGradient></defs>";
    fill = `url(#${id})`;
  }
  let out = defs + seg(1, track);
  if (n.overlay != null && n.overlayPosition === "below") out += seg(n.overlay, overlay);
  out += seg(n.value, fill, n.start);
  if (n.overlay != null && n.overlayPosition !== "below") out += seg(n.overlay, overlay);
  if (n.tick != null) {
    const width = 1.5, over = Math.max(n.tickOverhang, 0);
    const x = clamp(w * clamp(n.tick, 0, 1) - width / 2, 0, Math.max(w - width, 0));
    out += rect(x, -over, width, h + 2 * over, 0, n.tickColor ? pal.css(n.tickColor) : "rgba(255,255,255,0.55)");
  }
  return out;
}

// MARK: - moon

/** The lit part of the disc as points in a `size` square, as MoonGeometry.litOutline. */
export function moonOutline(phase, size, segments = 48) {
  const p = phase - Math.floor(phase);
  const r = size / 2 - 1, c = size / 2;
  const dir = p <= 0.5 ? 1 : -1, bulge = Math.cos(2 * Math.PI * p);
  const pts = [];
  for (let i = 0; i <= segments; i++) {
    const a = Math.PI * i / segments;
    pts.push([c + dir * r * Math.sin(a), c - r * Math.cos(a)]);
  }
  for (let i = 0; i <= segments; i++) {
    const a = Math.PI * (segments - i) / segments;
    pts.push([c + dir * r * bulge * Math.sin(a), c - r * Math.cos(a)]);
  }
  return pts;
}

export function moonSVG(n, w, h, env) {
  const { pal } = env;
  const side = Math.min(w, h);
  if (side <= 0) return "";
  const c = side / 2, r = side / 2 - 1;
  const track = n.trackColor ? pal.css(n.trackColor) : "rgba(255,255,255,0.08)";
  const d = moonOutline(n.phase, side).map(([x, y], i) => `${i ? "L" : "M"}${f(x)} ${f(y)}`).join("") + "Z";
  return `<g transform="translate(${f((w - side) / 2)} ${f((h - side) / 2)})"><circle cx="${f(c)}" cy="${f(c)}" r="${f(r)}" fill="${track}"/><path d="${d}" fill="${pal.css(n.color)}"/></g>`;
}

// MARK: - matrix

/** Every cell of the panel: unlit ones faint, lit ones in `color`. */
export function matrixSVG(n, w, h, env) {
  const { pal } = env;
  const layout = matrixLayout(n.text, n.cells === "segments", n.size);
  const lit = pal.css(n.color), off = n.offColor ? pal.css(n.offColor) : "rgba(255,255,255,0.065)";
  let out = `<g transform="translate(${f((w - layout.width) / 2)} ${f((h - layout.height) / 2)})">`;
  for (const cell of layout.cells) {
    const fill = cell.lit ? lit : off;
    if (cell.kind === "dot") out += `<circle cx="${f(cell.x)}" cy="${f(cell.y)}" r="${f(cell.radius)}" fill="${fill}"/>`;
    else if (cell.kind === "rect") out += rect(cell.x, cell.y, cell.width, cell.height, cell.radius, fill);
    else out += `<polygon points="${cell.points.map(f).join(" ")}" fill="${fill}"/>`;
  }
  return out + "</g>";
}

// MARK: - ring

/** Points of an arc `from`...`to` radians (clockwise on screen) as an SVG path. */
export function arcPath(cx, cy, r, from, to) {
  const x0 = cx + r * Math.cos(from), y0 = cy + r * Math.sin(from);
  const x1 = cx + r * Math.cos(to), y1 = cy + r * Math.sin(to);
  const large = to - from > Math.PI ? 1 : 0;
  return `M${f(x0)} ${f(y0)}A${f(r)} ${f(r)} 0 ${large} 1 ${f(x1)} ${f(y1)}`;
}

export function ringSVG(n, w, h, env) {
  const { pal } = env;
  const side = Math.min(w, h);
  if (side <= 0) return "";
  const { thickness } = n;
  const color = pal.css(n.color, "accent");
  const track = n.trackColor ? pal.css(n.trackColor) : cssColor(withAlpha(pal.rgba(n.color, "accent"), 0.15));
  const cx = w / 2, cy = h / 2;
  const geometry = ringGeometry(side, n);
  const r = geometry.radius, sweep = geometry.sweep;
  // 90 degrees points straight down, so the gap is centered at the bottom
  // (a full circle starts at the top).
  const start = geometry.start;
  const arc = (fraction, c) => {
    const span = sweep * fraction;
    if (span <= 0) return "";
    // A full circle can't be one SVG arc (start and end are the same point).
    if (span >= 2 * Math.PI - 1e-6) {
      return `<circle cx="${f(cx)}" cy="${f(cy)}" r="${f(r)}" fill="none" stroke="${c}" stroke-width="${f(thickness)}"/>`;
    }
    const d = arcPath(cx, cy, r, start, start + span);
    return `<path d="${d}" fill="none" stroke="${c}" stroke-width="${f(thickness)}" stroke-linecap="round"/>`;
  };
  const marks = n.ticks > 0 || n.dot || n.labels.length ? ringMarksSVG(n, geometry, cx, cy, env) : "";
  return arc(1, track) + arc(clamp(n.value, 0, 1), color) + marks;
}

// MARK: - spark

/** The line's points and the dot ({ x, y, radius } or null) of a spark in a w by h box, as SparkGeometry; null: nothing to draw. */
export function sparkGeometry(n, w, h) {
  const { values, strokeWidth: sw, dotAt } = n;
  const last = values.length - 1;
  if (last < 1 || w <= 0 || h <= 0) return null;
  const inset = sw / 2 + (dotAt != null ? sw * 2.5 : n.dot ? sw : 0);
  const pw = Math.max(0, w - 2 * inset), ph = Math.max(0, h - 2 * inset);
  const lo = n.min ?? Math.min(...values), hi = n.max ?? Math.max(...values);
  const points = values.map((v, i) => {
    const t = hi > lo ? (clamp(v, lo, hi) - lo) / (hi - lo) : 0.5;
    return { x: inset + (pw * i) / last, y: inset + ph * (1 - t) };
  });
  let dot = null;
  if (dotAt != null) {
    // Between two points, at a fraction of the width.
    const position = clamp(dotAt, 0, 1) * last;
    const i = Math.min(Math.floor(position), last - 1);
    const a = points[i], b = points[i + 1], t = position - i;
    dot = { x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t, radius: sw * 2.5 };
  } else if (n.dot) dot = { ...points[last], radius: sw * 1.5 };
  return { points, dot };
}

export function sparkSVG(n, w, h, env) {
  const geometry = sparkGeometry(n, w, h);
  if (!geometry) return "";
  const { points, dot } = geometry;
  const { pal } = env;
  const color = pal.css(n.color, "accent");
  const line = points.map(({ x, y }) => `${f(x)},${f(y)}`).join(" ");
  let out = "";
  if (n.fill) {
    const area = `${f(points[0].x)},${f(h)} ${line} ${f(points[points.length - 1].x)},${f(h)}`;
    out += `<polygon points="${area}" fill="${pal.css(n.fill)}"/>`;
  }
  out += `<polyline points="${line}" fill="none" stroke="${color}" stroke-width="${f(n.strokeWidth)}" stroke-linecap="round" stroke-linejoin="round"/>`;
  if (dot) {
    out += `<circle cx="${f(dot.x)}" cy="${f(dot.y)}" r="${f(dot.radius)}" fill="${n.dotAt == null ? color : pal.css(n.dotColor ?? n.color, "accent")}"/>`;
  }
  return out;
}

// MARK: - divider

export function dividerSVG(n, w, h, env) {
  const t = n.thickness;
  const c = env.pal.css(n.color);
  return n.axis === "v" ? rect((w - t) / 2, 0, t, h, 0, c) : rect(0, (h - t) / 2, w, t, 0, c);
}

// MARK: - bars

export function barsSVG(n, w, h, env) {
  const { values, gap } = n;
  const count = values.length;
  if (!count || w <= 0 || h <= 0) return "";
  const bw = n.barWidth ?? Math.max(0, (w - gap * (count - 1)) / count);
  const top = n.max > 0 ? n.max : 1;
  let out = "";
  values.forEach((v, i) => {
    const fraction = clamp(v / top, 0, 1);
    if (fraction <= 0) return;
    const bh = Math.max(1, h * fraction);
    const color = env.pal.css(n.colors[i], "accent");
    out += rect(i * (bw + gap), h - bh, bw, bh, Math.min(2, bw / 2, bh / 2), color);
  });
  return out;
}

// MARK: - stackedBar

export function stackedBarSVG(n, w, h, env) {
  if (w <= 0 || h <= 0) return "";
  const radius = Math.min(n.radius, h / 2, w / 2);
  const id = `vr-clip-${++clipSerial}`;
  let out = `<clipPath id="${id}">${rect(0, 0, w, h, radius, "#000")}</clipPath>`;
  out += rect(0, 0, w, h, radius, env.pal.css(n.trackColor));
  let x = 0, segs = "";
  for (const s of n.segments) {
    const sw = w * clamp(s.value, 0, 1);
    if (sw <= 0) continue;
    segs += rect(x, 0, sw, h, 0, env.pal.css(s.color));
    x += sw;
  }
  return out + `<g clip-path="url(#${id})">${segs}</g>`;
}

// MARK: - heatmap

export function heatmapSVG(n, w, h, env) {
  const { cell, gap } = n;
  const radius = Math.min(n.radius, cell / 2);
  const track = env.pal.css(n.trackColor);
  let out = "";
  n.cells.forEach((spec, i) => {
    const { column, row } = heatmapPosition(n, i);
    out += rect(column * (cell + gap), row * (cell + gap), cell, cell, radius, spec ? env.pal.css(spec) : track);
  });
  return out;
}

// MARK: - timeline

export const TIMELINE_LABEL_HEIGHT = 12;

/** The tick labels that are drawn: each must clear the previous by 4. Pure given widths. */
export function visibleTicks(ticks, width, textWidth) {
  const out = [];
  let right = -Infinity;
  for (const t of ticks) {
    if (!t.label) continue;
    const mw = textWidth(t.label);
    let left = t.at * width - mw / 2;
    left = Math.min(Math.max(left, 0), Math.max(0, width - mw));
    if (left < right + 4) continue;
    out.push({ label: t.label, left, width: mw });
    right = left + mw;
  }
  return out;
}

/** An item label cut with an ellipsis to fit `room`; null when nothing fits. */
export function fitLabel(label, room, textWidth) {
  let chars = [...label];
  let text = label;
  let mw = textWidth(text);
  while (mw > room && chars.length > 1) {
    chars.pop();
    text = chars.join("").trimEnd() + "…";
    mw = textWidth(text);
  }
  return mw <= room ? text : null;
}

export function timelineSVG(n, w, h, env) {
  if (w <= 0 || h <= 0) return "";
  const { pal, theme } = env;
  const { ticks } = n;
  const axisY = ticks.length === 0 ? h : Math.max(0, h - TIMELINE_LABEL_HEIGHT);
  const area = Math.max(0, axisY - 2);
  const lanes = Math.max(n.lanes, 1);
  const laneGap = 2;
  const laneHeight = Math.max(1, (area - laneGap * (lanes - 1)) / lanes);
  const font = (size, weight) => fontShorthand({ size, weight, font: "sans" }, theme);
  const itemFont = font(10, 500), tickFont = font(9, 400);
  const itemWidth = (s) => env.textWidth({ size: 10, weight: 500, font: "sans" }, s);
  const tickWidth = (s) => env.textWidth({ size: 9, weight: 400, font: "sans" }, s);
  let out = "";
  const grid = pal.css("dim@0.3");
  for (const t of ticks) {
    const x = Math.round(t.at * w) + 0.25;
    out += rect(x - 0.25, 0, 0.5, area, 0, grid);
  }
  for (const item of n.items) {
    const x0 = item.start * w;
    const top = (item.lane || 0) * (laneHeight + laneGap);
    const color = pal.css(item.color);
    if (item.end == null) {
      const r = Math.min(laneHeight / 2, 4);
      out += `<circle cx="${f(x0)}" cy="${f(top + laneHeight / 2)}" r="${f(r)}" fill="${color}"/>`;
      continue;
    }
    const bw = Math.max(item.end * w - x0, 3);
    out += rect(x0, top, bw, laneHeight, Math.min(3, laneHeight / 2, bw / 2), color);
    const room = bw - 12;
    if (item.label && laneHeight >= 12 && room >= 14) {
      const text = fitLabel(item.label, room, itemWidth);
      if (text) {
        out += `<text x="${f(x0 + 6)}" y="${f(top + laneHeight / 2)}" dominant-baseline="central" style="font:${esc(itemFont)}" fill="${pal.css("bg")}">${esc(text)}</text>`;
      }
    }
  }
  if (n.now != null) {
    out += rect(n.now * w - 0.75, 0, 1.5, area, 0, pal.css(n.nowColor));
  }
  const dim = pal.css("dim");
  for (const t of visibleTicks(ticks, w, tickWidth)) {
    out += `<text x="${f(t.left)}" y="${f(axisY + TIMELINE_LABEL_HEIGHT / 2)}" dominant-baseline="central" style="font:${esc(tickFont)}" fill="${dim}">${esc(t.label)}</text>`;
  }
  return out;
}

export const DRAWERS = {
  bar: barSVG, ring: ringSVG, spark: sparkSVG, divider: dividerSVG, bars: barsSVG,
  stackedBar: stackedBarSVG, heatmap: heatmapSVG, timeline: timelineSVG, analog: analogSVG, moon: moonSVG, matrix: matrixSVG,
};
