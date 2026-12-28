// Runs the vestal binary for the website's build and the gallery's, and draws
// the samples with it.

import { execFile } from "node:child_process";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { availableParallelism } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const root = fileURLToPath(new URL("..", import.meta.url)).replace(/\/$/, "");
export const samplesDir = join(root, "Resources", "samples");

/** The binary at `path`; without one, the one installed with this file, what `swift build` made, or the one on PATH. */
export function findVestal(path) {
  if (path) return resolve(path);
  const installed = root.endsWith("/share/vestal");
  return (installed ? ["../../bin/vestal"] : [".build/release/vestal", ".build/debug/vestal"]).map((p) => join(root, p)).find(existsSync) || "vestal";
}

// The environment `vestal gallery` draws in, so every render matches its PNGs.
const env = { ...process.env, TZ: "UTC", VESTAL_LOCALE: process.env.VESTAL_LOCALE || "en_US@hours=h23" };

// As many at once as there are processors; the others wait for their turn.
let free = availableParallelism();
const waiting = [];

/**
 * What running the binary at `path` takes:
 *   run(argv, { allowFail, more }) -> { code, stdout, stderr }
 *   render(argv) -> the render model
 *   samples(names) -> the samples (all of them by default) with their render models
 */
export function vestal(path) {
  async function run(argv, { allowFail = false, more = {} } = {}) {
    if (free > 0) free--;
    else await new Promise((go) => waiting.push(go));
    const r = await new Promise((done) => {
      execFile(path, argv, { cwd: root, env: { ...env, ...more }, maxBuffer: 256 << 20 }, (error, stdout, stderr) => done({ error, code: error ? error.code : 0, stdout, stderr }));
    });
    if (waiting.length) waiting.shift()();
    else free++;
    if (r.error && !(allowFail && typeof r.code === "number")) throw new Error(`vestal ${argv.join(" ")}: ${r.error.signal || r.code}\n${r.stderr}`);
    return r;
  }

  // The samples' data names pictures by their path in the repository. vestal
  // draws a local picture only from a cache folder, so the samples pose as one,
  // and the absolute path it prints is cut back.
  const render = async (argv) => JSON.parse((await run(["render", "--json", ...argv], { more: { XDG_CACHE_HOME: samplesDir } })).stdout.replaceAll(`${root}/`, ""));

  async function sample(name) {
    const dir = join(samplesDir, name);
    const meta = JSON.parse(readFileSync(join(dir, "sample.json"), "utf8"));
    const argv = ["--config", join(dir, "config.json"), "--at", meta.at];
    if (existsSync(join(dir, "data"))) argv.push("--data", join(dir, "data"));
    const snapshot = await render(argv);
    // Several views: one snapshot per view, so the mount can page between them offline.
    let views = null;
    if (snapshot.views && snapshot.views.length > 1) {
      views = Object.fromEntries(await Promise.all(snapshot.views.map(async ({ name: view }) => [view, view === snapshot.view ? snapshot : await render([...argv, "--view", view])])));
    }
    return { name, kind: meta.kind, title: meta.title, description: meta.description, preset: meta.preset || null, tags: meta.tags || [], size: meta.size, at: meta.at, snapshot, views };
  }
  const samples = (names = sampleNames()) => Promise.all(names.map(sample));

  return { run, render, samples };
}

export const sampleNames = () => readdirSync(samplesDir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name).sort();
