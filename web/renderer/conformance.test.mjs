// The renderer against what the core has: Fixtures/render/conformance.json,
// written by ConformanceTests (`VESTAL_UPDATE_GOLDENS=1 swift test --filter ConformanceTests`).
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { NODE_DEFAULTS, fillDefaults } from "./nodes.js";
import {
  analogTime, handAngles, isDay, analogGeometry, analogTicks, analogDots, flipLayout, colonSquares, changedTiles, ringGeometry, matrixLayout, FLIP_HALF_MS,
} from "./clock.js";
import { moonOutline, sparkGeometry } from "./draw.js";
import { neighbor, transitionKind, PageSwipe, SLIDE_MS, FADE_MS } from "./pages.js";
import { skyAt, libraryUniforms } from "./backgrounds.js";
import { applyPatch } from "./patch.js";
import { Layout } from "./layout.js";

const fixture = (name) => JSON.parse(readFileSync(new URL(`../../Tests/VestalCoreTests/Fixtures/render/${name}.json`, import.meta.url), "utf8"));
const core = fixture("conformance");

/** Every field of `expected` is in `actual`, numbers within 1e-6 (null: null or absent). */
function same(actual, expected, path) {
  if (expected === null) assert.equal(actual ?? null, null, path);
  else if (typeof expected === "number") assert.ok(Math.abs(actual - expected) <= 1.5e-6, `${path}: ${actual}, the core has ${expected}`);
  else if (typeof expected !== "object") assert.equal(actual, expected, path);
  else {
    assert.ok(actual, `${path} is missing`);
    if (Array.isArray(expected)) assert.equal(actual.length, expected.length, `${path}: length`);
    for (const key of Object.keys(expected)) same(actual[key], expected[key], `${path}.${key}`);
  }
}

/** One test per section: `compute(case)` gives the fields to compare with the case's. */
function compare(section, compute) {
  test(`${section} as the core has it`, () => {
    assert.ok(core[section].length > 0);
    core[section].forEach((c, i) => {
      const { actual, expected } = compute(c);
      same(actual, expected, `${section}[${i}]`);
    });
  });
}

test("node defaults as the core decodes them", () => {
  const set = (fields) => Object.fromEntries(Object.entries(fields).filter(([, v]) => v !== null));
  assert.deepEqual(NODE_DEFAULTS, Object.fromEntries(core.defaults.map(({ type, fields }) => [type, set(fields)])));
});

test("every field of a node is read somewhere", () => {
  const source = ["layout", "text", "draw", "clock", "dom"].map((f) => readFileSync(new URL(`./${f}.js`, import.meta.url), "utf8")).join("\n");
  const unread = new Set(core.defaults.flatMap(({ fields }) => Object.keys(fields)).filter((key) => !new RegExp(`\\b${key}\\b`).test(source)));
  assert.deepEqual([...unread], []);
});

compare("sizes", ({ axis, node, width, height }) => {
  const layout = new Layout({ type: "stack", axis, children: [node] }, {});
  return { actual: [layout.contentWidth(node), layout.contentHeight(node, width)], expected: [width, height] };
});

compare("time", ({ at, zone, time, angles }) => {
  const actual = analogTime(new Date(at), zone);
  return { actual: { time: actual, angles: Object.fromEntries(Object.keys(angles).map((mode) => [mode, handAngles(actual, mode)])) }, expected: { time, angles } };
});

test("day and night as the core has them", () => assert.deepEqual(core.day.map((_, hour) => isDay(hour)), core.day));

compare("analog", ({ size, ticks, seconds, dateWindow, numerals, ...expected }) => {
  const geometry = analogGeometry(size, ticks, seconds, dateWindow, numerals);
  return { actual: { geometry, marks: analogTicks(geometry), dots: analogDots(geometry) }, expected };
});

compare("flip", ({ text, small, size, smallSize, ...expected }) => {
  const layout = flipLayout(text, small, size, smallSize);
  return { actual: { layout, colon: colonSquares(layout.height, size / 90) }, expected };
});

compare("flipChanges", ({ old, new: next, changed }) => ({ actual: changedTiles(old, next), expected: changed }));

compare("ring", ({ side, node, ...expected }) => {
  const n = fillDefaults({ ...node, type: "ring" });
  const g = ringGeometry(side, n);
  const marks = Array.from({ length: g.ticks }, (_, i) => ({ angle: g.angle(g.tickFraction(i)), major: g.isMajor(i), radii: g.tickRadii(g.isMajor(i)) }));
  return { actual: { geometry: g, full: g.full, marks, labels: n.labels.map((_, i) => g.angle(g.labelFraction(i, n.labels.length))) }, expected };
});

compare("matrix", ({ text, segments, size, ...expected }) => ({ actual: matrixLayout(text, segments, size), expected }));

compare("moon", ({ phase, size, segments, points }) => ({ actual: moonOutline(phase, size, segments).map(([x, y]) => ({ x, y })), expected: points }));

compare("spark", ({ node, width, height, geometry }) => ({ actual: sparkGeometry(fillDefaults({ ...node, type: "spark" }), width, height), expected: geometry }));

compare("neighbor", ({ index, wrap, ...expected }) => {
  const pages = { items: [{ name: "a" }, { name: "b" }, { name: "c" }], index, wrap };
  return { actual: { previous: neighbor(pages, -1), next: neighbor(pages, 1) }, expected };
});

compare("motion", ({ transition, direction, reduceMotion, kind }) => ({ actual: transitionKind(transition, direction, reduceMotion), expected: kind }));

compare("milliseconds", (expected) => ({ actual: { slide: SLIDE_MS, fade: FADE_MS, flipHalf: FLIP_HALF_MS }, expected }));

compare("swipe", ({ width, previous, next, events }) => {
  const swipe = new PageSwipe({ width, canGoPrevious: previous, canGoNext: next });
  return { actual: events.map((e) => swipe.handle(e.dx, e.dy, e.phase, e.time)), expected: events.map((e) => e.output) };
});

compare("sky", ({ hour, sky }) => ({ actual: skyAt(hour), expected: sky }));

compare("uniforms", ({ name, params, hour, uniforms: { p, colors, timeScale } }) => {
  const u = libraryUniforms(name, params, hour);
  return { actual: { p: u.p, colors: u.c, timeScale: u.timeScale }, expected: { p, colors, timeScale } };
});

test("a patched dashboard as the core has it", () => {
  const snapshot = fixture("dashboard");
  assert.equal(applyPatch(snapshot, fixture("dashboard-patch")).ok, true);
  const nodes = [];
  const walk = (node) => {
    nodes.push({ id: node.id, type: node.type, ...(node.type === "text" ? { text: node.text } : {}) });
    for (const child of node.children ?? (node.center ? [node.center] : [])) walk(child);
  };
  walk(snapshot.root);
  assert.deepEqual(nodes, core.patched);
});
