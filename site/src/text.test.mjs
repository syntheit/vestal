import test from "node:test";
import assert from "node:assert/strict";
import { mark } from "./text.js";

test("a second word that is part of <mark> or of an entity", () => {
  assert.equal(mark("Colors, icons & thresholds", ["color", "a"]), "<mark>Color</mark>s, icons &amp; thresholds");
  assert.equal(mark("The `row` marks", ["mark", "r"]), "The `<mark>r</mark>ow` <mark>mark</mark>s");
  assert.equal(mark("a < b & c", ["amp", "lt"]), "a &lt; b &amp; c");
});

test("the longest word wins, and case and regular expression characters are text", () => {
  assert.equal(mark("Widgets", ["w", "widget"]), "<mark>Widget</mark>s");
  assert.equal(mark("jq: .a | f(x)", ["(", ".a"]), "jq: <mark>.a</mark> | f<mark>(</mark>x)");
  assert.equal(mark("nothing", ["zz"]), "nothing");
});
