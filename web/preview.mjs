#!/usr/bin/env node
// Shows a draft config in a browser, drawn by the web renderer, and follows the
// file as it changes:
//
//   node web/preview.mjs draft.json [--port <n>] [--allow-commands] [--vestal <path>]
//
// package.nix installs it as `vestal-preview`; node is the user's own.
// It runs `vestal daemon --draft`, which starts no program of the draft's, with
// folders of its own, so a vestal in use is not asked or replaced. The page
// gets that instance's `subscribe` stream (docs/reference/protocol.md) as
// server-sent events and posts clicks and keys back. The server listens on
// 127.0.0.1; every path starts with a random token.

import { execFile, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, statSync, watchFile } from "node:fs";
import { createServer } from "node:http";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { dirname, extname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { findVestal } from "./samples.mjs";

const PAGE = `<!DOCTYPE html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>vestal draft</title>
<link rel="icon" href="data:,">
<link rel="stylesheet" href="page.css">
<main></main>
<ul></ul>
<script type="module" src="page.js"></script>
</html>
`;

const PAGE_CSS = `
body { display: flex; flex-direction: column; height: 100vh; margin: 0; background: #111; }
main { flex: 1; min-height: 0; }
ul { max-height: 30vh; overflow: auto; margin: 0; padding: 10px 16px; list-style: none; background: #1c1c1c; color: #ddd; border-top: 1px solid #333;
  font: 13px/1.5 ui-monospace, monospace; overflow-wrap: anywhere; }
ul:empty { display: none; }
`;

const PAGE_JS = `
import { mount } from "./renderer/index.js";
const main = document.querySelector("main"), list = document.querySelector("ul");
const base = (name) => new URL(name + "/", location.href).href;
let view, stream, notes = [], lost = "";
const show = () => list.replaceChildren(...[lost, ...notes].filter(Boolean).map((text) => Object.assign(document.createElement("li"), { textContent: text })));
const input = (message) => message.cmd === "snapshot" ? follow() : fetch("input", { method: "POST", body: JSON.stringify(message) });
function follow() {
  if (stream) stream.close();
  stream = new EventSource("events");
  stream.onopen = () => { lost = ""; show(); };
  stream.onerror = () => { lost = "The preview has stopped."; show(); };
  stream.addEventListener("notes", (event) => { notes = JSON.parse(event.data); show(); });
  stream.onmessage = (event) => {
    const message = JSON.parse(event.data);
    if (view) view.update(message);
    else if (message.type === "snapshot") {
      view = mount(main, message, { onInput: input, assets: { icons: base("icons"), fonts: base("fonts"), shaders: base("shaders") } });
      main.focus();
    }
  };
}
follow();
`;

const HEADERS = {
  "Cache-Control": "no-store",
  "Content-Security-Policy": "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
};
const TYPES = { ".js": "text/javascript", ".ttf": "font/ttf", ".glsl": "text/plain" };

// What the page loads, in the source tree and where package.nix installs it.
const here = dirname(fileURLToPath(import.meta.url));
const FOLDERS = Object.fromEntries([["renderer", "renderer"], ...["icons", "fonts", "shaders"].map((name) => [name, `../Resources/${name}`, `../${name}`, name])]
  .map(([name, ...paths]) => [name, paths.map((path) => join(here, path))]));

/** The bytes of a file the page loads, or null. */
function readAsset(path) {
  const [folder, ...rest] = path.split("/");
  if (!Object.hasOwn(FOLDERS, folder) || !Object.hasOwn(TYPES, extname(path))) return null;
  for (const root of FOLDERS[folder]) {
    const file = join(root, ...rest);
    if (file.startsWith(root + sep) && statSync(file, { throwIfNoEntry: false })?.isFile()) return readFileSync(file);
  }
  return null;
}

// Text of the draft's, with what could rewrite the terminal's lines escaped.
const plain = (text) => text.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, (c) => `\\u{${c.codePointAt(0).toString(16)}}`);

/** Calls `each` with every line of `stream`. Only \n ends one: readline also splits at U+2028, which JSON holds as it is. */
function lines(stream, each) {
  let rest = "";
  stream.setEncoding("utf8").on("data", (chunk) => {
    const parts = (rest + chunk).split("\n");
    rest = parts.pop();
    parts.forEach(each);
  });
}

function options() {
  try {
    const { values, positionals } = parseArgs({
      allowPositionals: true,
      options: { port: { type: "string", default: "0" }, "allow-commands": { type: "boolean", default: false }, vestal: { type: "string" } },
    });
    if (positionals.length === 1 && /^\d{1,5}$/.test(values.port) && values.port < 65536) {
      return { ...values, draft: resolve(positionals[0]) };
    }
  } catch { /* the usage */ }
  console.error("usage: vestal-preview <draft.json> [--port <n>] [--allow-commands] [--vestal <path>]");
  process.exit(2);
}

const { draft, port, vestal, "allow-commands": allowCommands } = options();
if (process.platform === "darwin") {
  // The socket's folder can't be chosen there, so the instance would get in the way of the user's.
  console.error("vestal-preview: not on macOS; use `vestal screenshot`, which needs no window there");
  process.exit(5);
}
const binary = findVestal(vestal);
const folder = mkdtempSync(join(tmpdir(), "vestal-preview-"));
const { XDG_RUNTIME_DIR: runtime, WAYLAND_DISPLAY: display, PIPEWIRE_RUNTIME_DIR: pipewire } = process.env;
const env = {
  ...process.env, VESTAL_CONFIG: draft, XDG_RUNTIME_DIR: folder, TMPDIR: folder, XDG_CACHE_HOME: folder,
  PIPEWIRE_RUNTIME_DIR: pipewire || runtime, // the volume
  ...(runtime && display && { WAYLAND_DISPLAY: resolve(runtime, display) }), // what a `copy` or `run` starts
};
const token = randomBytes(24).toString("hex");
let daemon = null;
let notes = [], printed = "";
/** The open pages: each one's response, and its subscription once there is one. */
const pages = new Map();

process.on("exit", () => {
  if (daemon) daemon.kill();
  rmSync(folder, { recursive: true, force: true });
});
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => {
  if (!daemon) process.exit(0);
  // Until the instance has ended it can write to its folder.
  daemon.removeAllListeners("close").on("close", () => process.exit(0));
  daemon.kill();
});
function fail(message) {
  console.error(`vestal-preview: ${message}`);
  process.exit(1);
}

// MARK: The draft

const checkConfig = (...flags) => new Promise((done) => {
  execFile(binary, ["check-config", "--json", ...flags, draft], { env, maxBuffer: 64 << 20 }, (error, stdout, stderr) => {
    try { done(JSON.parse(stdout)); } catch { done({ status: "unreadable", problem: stderr.trim() || error?.message }); }
  });
});

const CLAUDE = "https://api.anthropic.com/api/oauth/usage";
// How vestal itself reads the volume, in a draft too.
const VOLUME = JSON.stringify([["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"], []]);

/** Says what the draft has wrong, and what it runs and contacts. True when that is enough to start it. */
async function check() {
  const [report, reach] = await Promise.all([checkConfig(), checkConfig("--commands", "--platform", "linux")]);
  const findings = (report.diagnostics || []).filter((d) => d.severity !== "info").map((d) => `${d.severity}: ${d.pointer || "/"}: ${d.message}`);
  if (report.problem) findings.push(report.problem);
  else if (reach.problem) findings.push(`the programs and hosts can't be listed: ${reach.problem}`);
  const list = (before, names) => names.length ? `, ${before}${names.join(", ")}` : "";
  const programs = (reach.commands || []).filter((c) => JSON.stringify([c.argv, c.env]) !== VOLUME)
    .map((c) => `${c.argv.join(" ")} (${c.trigger})${list("sets ", c.env)}`);
  // Without --allow-commands no click, link or picture asks, nor does the claude source.
  const asked = (a) => !/^(an action of|a link of|a picture of|the background)/.test(a.trigger) && (a.address !== CLAUDE || a.secrets.length > 0);
  const contacts = (reach.addresses || []).filter((a) => allowCommands || asked(a)).map((a) =>
    `contacts ${a.host ?? a.address} (${a.trigger})${list("sends the secret ", a.secrets)}${list("sends the variable ", a.env)}${list("can send data from ", a.dataFrom)}`);
  const unknown = (reach.incomplete || []).map((pointer) => `${pointer}: opens too many popups to list all that they run and contact`);
  notes = [...findings, ...(allowCommands ? [] : programs.map((p) => `not run without --allow-commands: ${p}`))];
  const said = [...findings, ...programs.map((p) => `${allowCommands ? "runs" : "does not run"} ${p}`), ...contacts, ...unknown];
  const text = [`${draft}:${said.length ? "" : " ok"}`, ...said.map((line) => `  ${plain(line)}`)].join("\n");
  if (text !== printed) console.log(printed = text);
  for (const page of pages.keys()) sendNotes(page);
  return !report.problem && !(allowCommands && reach.problem);
}

// MARK: The instance

/** Joins `page` to the instance's stream, again when that ends (a start takes a moment). */
function follow(page) {
  const stream = connect(join(folder, "vestal.sock"));
  pages.set(page, stream);
  stream.on("error", () => {});
  stream.on("close", () => setTimeout(() => { if (pages.has(page)) follow(page); }, 200));
  stream.write(`${JSON.stringify({ cmd: "subscribe", role: "observer", control: true, protocol: [1], minor: 3, client: "preview" })}\n`);
  lines(stream, (line) => {
    page.write(`data: ${line}\n\n`);
    // It starts hidden, and Escape or a \`hide\` hides it: there is no window to open it again.
    const message = JSON.parse(line);
    if (message.type === "visibility" && !message.visible) {
      connect(join(folder, "vestal.sock")).on("error", () => {}).end(`${JSON.stringify({ cmd: "show", view: message.view })}\n`);
    }
  });
}

const sendNotes = (page) => page.write(`event: notes\ndata: ${JSON.stringify(notes)}\n\n`);

// MARK: The server

const server = createServer((request, response) => {
  const reply = (status, type, body) => response.writeHead(status, { ...HEADERS, "Content-Type": `${type}; charset=utf-8` }).end(body);
  // A page of another name that resolves here (DNS rebinding) is refused. Any port: it may be forwarded.
  const [, given, path] = /^\/([^/]*)\/(.*)$/.exec(request.url) || [];
  if (!/^(127\.0\.0\.1|localhost)(:\d+)?$/.test(request.headers.host || "") || given !== token) return reply(403, "text/plain", "forbidden\n");

  if (request.method === "POST" && path === "input") {
    let body = "";
    request.setEncoding("utf8").on("data", (chunk) => { if ((body += chunk).length > 16384) request.destroy(); });
    return request.on("end", () => {
      try {
        [...pages.values()].at(-1)?.write(`${JSON.stringify(JSON.parse(body))}\n`);
        reply(200, "text/plain", "");
      } catch { reply(400, "text/plain", "not JSON\n"); }
    });
  }
  if (request.method !== "GET") return reply(405, "text/plain", "GET, or POST input\n");
  if (path === "") return reply(200, "text/html", PAGE);
  if (path === "page.css") return reply(200, "text/css", PAGE_CSS);
  if (path === "page.js") return reply(200, "text/javascript", PAGE_JS);
  if (path === "events") {
    response.writeHead(200, { ...HEADERS, "Content-Type": "text/event-stream" });
    response.on("close", () => { const stream = pages.get(response); pages.delete(response); stream.destroy(); });
    sendNotes(response);
    return follow(response);
  }
  const asset = readAsset(path);
  return asset ? reply(200, TYPES[extname(path)], asset) : reply(404, "text/plain", "not found\n");
});

if (!await check()) process.exit(1);
watchFile(draft, { interval: 300 }, check);
server.on("error", (error) => fail(error.message));
server.listen(Number(port), "127.0.0.1", () => {
  // Detached: Ctrl-C ends this script, which then ends it.
  daemon = spawn(binary, ["daemon", "--headless", ...(allowCommands ? [] : ["--draft"])], { env, detached: true, stdio: ["ignore", "ignore", "pipe"] });
  lines(daemon.stderr, (line) => console.error(plain(line)));
  daemon.on("error", (error) => fail(`${binary}: ${error.message}`));
  daemon.on("close", (code) => fail(`vestal has ended (${code})`));
  console.log(`http://127.0.0.1:${server.address().port}/${token}/`);
});
