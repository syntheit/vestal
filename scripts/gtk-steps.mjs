#!/usr/bin/env node
// gtk-steps.mjs DIR [SEED]
//
// Whether the GTK UI ends up where it should: 40 times, `vestal` draws a real
// dashboard, takes 5 random steps (patches, some of which fail, and
// snapshots), and must look, frame by frame and pixel by pixel, like a fresh
// render of the last model. Writes the models and pictures to DIR, which must
// not exist. A run that differs is played again step by step, to name the first
// that does. Needs a compositor:
//
//   PATH="$PWD/.build/debug:$PATH" nix develop -c \
//     scripts/sandbox.sh --display software --size 1280x720 node scripts/gtk-steps.mjs DIR
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { applyPatch } from "../web/renderer/patch.js";

const [dir, seed = "1"] = process.argv.slice(2);
if (!dir || !Number(seed)) {
  console.error("usage: gtk-steps.mjs DIR [SEED]");
  process.exit(2);
}
mkdirSync(dir);
const RUNS = 40, STEPS = 5;

let state = Number(seed);
/** The next number of a fixed series, 0 up to 1 (mulberry32). */
function random() {
  state = (state + 0x6d2b79f5) | 0;
  let t = Math.imul(state ^ (state >>> 15), 1 | state);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32;
}
const pick = (list) => list[Math.floor(random() * list.length)];
const clone = structuredClone;

const nodesIn = (node) => [node, ...(node.children ?? []).flatMap(nodesIn), ...(node.center ? nodesIn(node.center) : [])];
const nodesOf = (model) => [...nodesIn(model.root), ...(model.popup ? nodesIn(model.popup.node) : [])];
/** A copy of `node` in the place of `id`. */
function graft(node, id) {
  const copy = clone(node);
  for (const each of nodesIn(copy)) each.id = id + each.id.slice(node.id.length);
  return copy;
}

// Every page of the starters and the full example, and the full one's popup.
const samples = new URL("../Resources/samples/", import.meta.url).pathname;
const models = [];
for (const name of ["dashboard-full", ...readdirSync(samples).filter((name) => name.startsWith("starter-"))]) {
  const sample = `${samples}${name}`;
  const { at } = JSON.parse(readFileSync(`${sample}/sample.json`));
  const data = existsSync(`${sample}/data`) ? `${sample}/data` : sample;
  const render = (...options) => {
    const args = ["render", "--json", "--config", `${sample}/config.json`, "--data", data, "--at", at, ...options];
    models.push(JSON.parse(execFileSync("vestal", args, { maxBuffer: 1 << 26, stdio: "pipe", encoding: "utf8" })));
    return models.at(-1);
  };
  const first = render();
  for (const page of first.pages?.items ?? []) if (page.name !== first.view) render("--view", page.name);
  if (name === "dashboard-full") render("--press", "alt+i");
}

/** Replaces a random node that `wanted` accepts with what `change` makes of it. */
const replace = (wanted, change) => (model) => {
  const node = pick(nodesOf(model).filter(wanted));
  return node && { op: "replace", id: node.id, node: { ...clone(node), ...change(node) } };
};
const operations = {
  color: replace((node) => node.type === "text" || node.type === "icon", () => ({ color: pick(["good", "bad", "accent", "dim", "text"]) })),
  text: replace((node) => node.type === "text", (node) => ({ text: [...node.text].reverse().join("") })), // as wide
  icon: replace((node) => node.type === "icon", () => pick(models.flatMap(nodesOf).filter((node) => node.glyph).map(({ name, glyph }) => ({ name, glyph })))),
  value: replace((node) => node.type === "bar" || node.type === "ring", () => ({ value: random() })),
  node: (model) => {
    const { id } = pick(nodesOf(model));
    return { op: "replace", id, node: graft(pick(nodesOf(pick(models))), id) };
  },
  root: () => {
    const { root, view } = pick(models);
    return { op: "root", node: clone(root), view };
  },
  open: () => ({ op: "popup", popup: { id: "popup", width: pick([360, 520]), node: graft(pick(nodesOf(pick(models))), "popup") } }),
  close: () => ({ op: "popup", popup: null }),
  theme: () => ({ op: "theme", theme: clone(pick(models).theme) }),
  colors: ({ theme }) => ({ op: "theme", theme: { ...clone(theme), colors: { ...theme.colors, text: pick(["#ffd0a0ff", "#a0d0ffff"]) } } }),
  background: ({ theme }) => ({ op: "theme", theme: { ...clone(theme), backgroundParams: { load: random() } } }),
};

/** Changes `model` with 1 to 3 random ops and returns them, named. */
function change(model) {
  const names = [], ops = [];
  const count = 1 + Math.floor(random() * 3);
  while (ops.length < count) {
    const name = pick(Object.keys(operations));
    const op = operations[name](model);
    if (!op) continue; // no such node
    names.push(op.id ? `${name} ${op.id}` : name);
    ops.push(clone(op));
    applyPatch(model, { base: model.seq, seq: model.seq, ops: [op] });
  }
  return { names: names.join(", "), ops };
}

/** The messages of a random step, what they are, and the model after them. */
function step(model) {
  const seq = model.seq + 1;
  const snapshot = (next) => ({ ...next, seq });
  const patch = (ops, base = model.seq) => ({ type: "patch", protocol: 1, seq, base, ops });
  const kind = random();
  if (kind < 0.1) {
    const next = snapshot(clone(pick(models)));
    return { next, name: `snapshot of ${next.view}`, messages: [next] };
  }
  const next = snapshot(clone(model));
  const { names, ops } = change(next);
  if (kind < 0.7) return { next, name: `patch: ${names}`, messages: [patch(ops)] };
  if (kind < 0.8) return { next, name: `snapshot with ${names}`, messages: [next] };
  if (kind < 0.85) return { next, name: `patch out of order, snapshot with ${names}`, messages: [patch(ops, seq), next] };
  // Other changes, which must be gone after the snapshot.
  const lost = change(clone(model));
  const failing = patch([...lost.ops, { op: "replace", id: "nowhere", node: { id: "nowhere", type: "spacer" } }]);
  return { next, name: `patch that fails after ${lost.names}, snapshot with ${names}`, messages: [failing, next] };
}

/** Draws a list of messages with a new UI; returns the frames and the picture. */
function draw(name, messages) {
  const files = messages.map((message, n) => {
    const file = `${dir}/${name}-${n}.json`;
    writeFileSync(file, JSON.stringify(message));
    return file;
  });
  const png = `${dir}/${name}.png`, frames = `${dir}/${name}-frames.json`;
  execFileSync("vestal", ["render-file", files[0], ...files.slice(1).flatMap((file) => ["--patch", file]), "--interval", "0.05",
    "--at", "2026-09-27T17:03:22Z", "--screenshot", png, "--frames", frames], { stdio: "pipe", encoding: "utf8" });
  return { frames: readFileSync(frames, "utf8"), png: readFileSync(png) };
}

/**
 * What differs after `steps`, which come fast enough to land in fades and page
 * changes. Other pixels get four more tries at the same speed: now and then all
 * icons are drawn with slightly different edges, and stay so. Nobody knows why.
 */
function difference(name, start, steps) {
  const fresh = draw(`${name}-fresh`, [steps.at(-1).next]);
  for (let tries = 1; tries <= 5; tries++) {
    const drawn = draw(name, [start, ...steps.flatMap((step) => step.messages)]);
    if (drawn.frames !== fresh.frames) return "frames";
    if (drawn.png.equals(fresh.png)) return null;
    console.log(`seed ${seed}, ${name}: other pixels at try ${tries}`);
  }
  return "pixels";
}

for (let run = 1; run <= RUNS; run++) {
  const start = { ...clone(pick(models)), seq: 1 };
  const steps = [];
  while (steps.length < STEPS) steps.push(step(steps.at(-1)?.next ?? start));
  const last = difference(`run${run}`, start, steps);
  if (!last) continue;
  for (let n = 1; n <= STEPS; n++) {
    const what = n < STEPS ? difference(`run${run}-step${n}`, start, steps.slice(0, n)) : last;
    if (!what) continue;
    console.error(`seed ${seed}, run ${run}, step ${n}: the ${what} differ from a fresh render (${dir}/run${run}${n < STEPS ? `-step${n}` : ""}*)`);
    for (const { name } of steps.slice(0, n)) console.error(`  ${name}`);
    break;
  }
  process.exit(1);
}
console.log(`seed ${seed}: ${RUNS * STEPS} steps from ${models.length} models match`);
