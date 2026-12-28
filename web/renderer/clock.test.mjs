import test from "node:test";
import assert from "node:assert/strict";
import { analogTime, polar, buildFlip, analogSVG, nextBeat, ClockDriver } from "./clock.js";
import { makePalette } from "./color.js";
import { fillDefaults } from "./nodes.js";

const close = (a, b, eps = 1e-9) => assert.ok(Math.abs(a - b) < eps, `${a} != ${b}`);
const NOW = new Date("2026-09-27T17:03:22Z");
const analog = (fields) => fillDefaults({ type: "analog", ...fields });

test("no zone, or an unknown one, is the system's", () => {
  const local = { hour: NOW.getHours(), minute: NOW.getMinutes(), second: NOW.getSeconds(), day: NOW.getDate() };
  assert.deepEqual(analogTime(NOW, null), local);
  assert.deepEqual(analogTime(NOW, "Nowhere/Else"), local);
});

test("polar is clockwise from twelve", () => {
  const [x, y] = polar(100, 100, 50, 90);
  close(x, 150);
  close(y, 100);
});

test("analog markup carries the hands and the fixed time", () => {
  const env = { pal: makePalette({}), theme: {}, now: NOW, timeZone: "UTC" };
  const svg = analogSVG(analog({ size: 260, ticks: "minutes", seconds: "sweep", dateWindow: true }), 260, 260, env);
  assert.match(svg, /data-hand="h"/);
  assert.match(svg, /data-hand="s"/);
  assert.match(svg, /data-mode="sweep"/);
  assert.match(svg, />27</);
  assert.match(svg, /role="img" aria-label="clock 17:03"/);
  assert.equal((svg.match(/<line /g) || []).length, 60 + 3);
});

test("a tick puts the new time in the face's name", () => {
  const el = {
    dataset: { alt: "clock" }, name: "clock 17:02",
    getAttribute() { return this.name; }, setAttribute(attribute, value) { assert.equal(attribute, "aria-label"); this.name = value; },
  };
  ClockDriver.prototype.tick.call({ coarse: false, reduced: () => false, faces: [{ el, zone: "UTC", mode: "none", c: 50 }] }, NOW);
  assert.equal(el.name, "clock 17:03");
});

test("small dials: a day or night fill", () => {
  const env = { pal: makePalette({}), theme: {}, now: NOW, timeZone: "UTC" };
  const node = analog({ size: 64, ticks: "dots", faceColor: "#ffffff1f", nightFaceColor: "#00000052" });
  // 17:03 UTC is day in London and night in Tokyo (02:03).
  const london = analogSVG({ ...node, zone: "Europe/London" }, 64, 64, env);
  const tokyo = analogSVG({ ...node, zone: "Asia/Tokyo" }, 64, 64, env);
  assert.match(london, /data-face="1"[^>]*fill="rgba\(255,255,255,0.122\)"/);
  assert.match(tokyo, /data-face="1"[^>]*fill="rgba\(0,0,0,0.322\)"/);
  assert.match(tokyo, /data-nightfill="rgba\(0,0,0,0.322\)"/);
  assert.equal((london.match(/<circle /g) || []).length, 1 + 12 + 1);
});

test("flip tiles sit in the middle of a wide box, in two tones, with a colon in the ink", () => {
  const element = () => ({ style: {}, children: [], appendChild(child) { this.children.push(child); } });
  globalThis.document = { createElement: element };
  try {
    const box = element();
    buildFlip(box, fillDefaults({ type: "flip", text: "1:2", color: "bad" }), 400, 150, { pal: makePalette({}), theme: {} });
    const [first, colon] = box.children;
    // 80 + 6 + 21 + 6 + 80 wide and 114 high.
    assert.match(first.style.cssText, /^left:103.5px;top:18px;/);
    assert.match(colon.style.cssText, /background:rgba\(240,107,107,0.75\)/);
    assert.deepEqual(first.children.slice(0, 2).map((half) => half.style.cssText.match(/background:([^;]*)/)[1]), ["rgba(42,44,53,1)", "rgba(31,33,42,1)"]);
  } finally {
    delete globalThis.document;
  }
});

test("the shared beat lands on whole seconds and minutes", () => {
  assert.equal(nextBeat(1000, 1000), 2000);
  assert.equal(nextBeat(1999, 1000), 2000);
  assert.equal(nextBeat(61_500, 60000), 120000);
  assert.equal(nextBeat(4_999, 5000), 5000);
});
