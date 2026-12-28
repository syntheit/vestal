import test from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { applyPatch } from "./renderer/patch.js";

// A vestal of one text, which every key press changes. Without --draft it ends.
// It writes to its folder once more after it is told to end.
const STUB = `#!${process.execPath}
const { createServer } = require("node:net");
const { mkdirSync } = require("node:fs");
const [command, ...flags] = process.argv.slice(2);
if (command === "check-config") {
  if (process.env.NO_LIST && flags.includes("--commands")) process.exit(1);
  console.log(JSON.stringify(flags.includes("--commands")
    ? { commands: [{ argv: ["gh", "api"], env: ["PATH"], trigger: 'source "prs", every 5m' },
                   { argv: ["wpctl", "set-volume"], env: [], trigger: 'source "loud", every 5m' },
                   { argv: ["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"], env: [], trigger: 'source "system", every 5s' }],
        files: [], incomplete: ["/widgets/deep"],
        addresses: [{ address: "https://a.test/x", host: "a.test", secrets: ["key"], env: [], dataFrom: [], trigger: 'source "a", every 5m' },
                    { address: "https://api.anthropic.com/api/oauth/usage", host: "api.anthropic.com", secrets: [], env: [], dataFrom: [], trigger: 'source "claude", every 5m' },
                    { address: "http://nas.test/", host: "nas.test", secrets: ["key"], env: [], dataFrom: [], trigger: 'widget "h", host "nas", every 5s' },
                    { address: "https://click.test/{{ . }}", host: "click.test", secrets: [], env: ["TOKEN"], dataFrom: ["a"], trigger: 'an action of key "c" (a click or its key)' }] }
    : { status: "errors", diagnostics: [{ severity: "error", pointer: "/widgets/a", message: "bad \\u001b[2J" }] }));
} else {
  console.error("config warning: \u001b[2J " + process.env.WAYLAND_DISPLAY);
  if (!flags.includes("--draft")) process.exit(9);
  process.on("SIGTERM", () => setTimeout(() => {
    mkdirSync(process.env.XDG_RUNTIME_DIR + "/state", { recursive: true });
    process.exit();
  }, 200));
  createServer((socket) => {
    const send = (message) => socket.write(JSON.stringify(message) + "\\n");
    socket.setEncoding("utf8").on("error", () => {}).on("data", (lines) => {
      for (const message of lines.trim().split("\\n").map(JSON.parse)) {
        if (message.cmd === "subscribe") {
          send({ type: "hello", protocol: 1 });
          send({ type: "snapshot", seq: 1, view: "main", root: { id: "main", type: "stack", children: [{ id: "main/a", type: "text", text: "one\\u2028two" }] } });
        } else if (message.cmd === "key") {
          send({ type: "patch", base: 1, seq: 2, ops: [{ op: "replace", id: "main/a", node: { id: "main/a", type: "text", text: message.key } }] });
        }
      }
    });
  }).listen(process.env.XDG_RUNTIME_DIR + "/vestal.sock");
}
`;

/** The arguments for node that show a draft with the stub, in a folder of their own. */
function setUp() {
  const folder = mkdtempSync(join(tmpdir(), "preview-test-"));
  writeFileSync(join(folder, "vestal"), STUB);
  chmodSync(join(folder, "vestal"), 0o755);
  writeFileSync(join(folder, "draft.json"), "{}");
  return { folder, argv: [fileURLToPath(new URL("preview.mjs", import.meta.url)), join(folder, "draft.json"), "--vestal", join(folder, "vestal")] };
}

/** The lines of a stream, which only \n ends (readline's also end at U+2028). */
async function* lines(stream) {
  let rest = "";
  for await (const chunk of stream.setEncoding("utf8")) {
    const parts = (rest + chunk).split("\n");
    rest = parts.pop();
    yield* parts;
  }
}

test("with --allow-commands the preview lists what clicks contact and every program, and escapes the instance's log", { skip: process.platform === "darwin" }, (t) => {
  const { folder, argv } = setUp();
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const { stdout, stderr, status } = spawnSync(process.execPath, [...argv, "--allow-commands"], {
    encoding: "utf8", env: { ...process.env, XDG_RUNTIME_DIR: "/run/x", WAYLAND_DISPLAY: "wayland-1" },
  });
  assert.deepEqual(stdout.split("\n").slice(1, 9), [
    "  error: /widgets/a: bad \\u{1b}[2J",
    '  runs gh api (source "prs", every 5m), sets PATH',
    '  runs wpctl set-volume (source "loud", every 5m)',
    '  contacts a.test (source "a", every 5m), sends the secret key',
    '  contacts api.anthropic.com (source "claude", every 5m)',
    '  contacts nas.test (widget "h", host "nas", every 5s), sends the secret key',
    '  contacts click.test (an action of key "c" (a click or its key)), sends the variable TOKEN, can send data from a',
    "  /widgets/deep: opens too many popups to list all that they run and contact",
  ]);
  assert.equal(stderr, "config warning: \\u{1b}[2J /run/x/wayland-1\nvestal-preview: vestal has ended (9)\n");
  assert.equal(status, 1);
});

test("with --allow-commands a draft whose programs can't be listed doesn't start", { skip: process.platform === "darwin" }, (t) => {
  const { folder, argv } = setUp();
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const { stdout, stderr, status } = spawnSync(process.execPath, [...argv, "--allow-commands"], { encoding: "utf8", env: { ...process.env, NO_LIST: "1" } });
  assert.match(stdout, /\n {2}the programs and hosts can't be listed: /);
  assert.equal(stderr, "");
  assert.equal(status, 1);
});

test("the preview asks for its token and its own name, and passes a key on and a patch back", { skip: process.platform === "darwin" }, async (t) => {
  const { folder, argv } = setUp();
  const preview = spawn(process.execPath, argv, { env: { ...process.env, TMPDIR: folder } });
  const ended = new Promise((done) => preview.on("exit", done));
  t.after(async () => {
    preview.kill();
    await ended;
    rmSync(folder, { recursive: true, force: true });
  });
  let printed = "", address;
  for await (const line of lines(preview.stdout)) {
    printed += `${line}\n`;
    if (line.startsWith("http:")) { address = new URL(line); break; }
  }
  assert.match(printed, /error: \/widgets\/a: bad \\u\{1b\}\[2J\n/);
  assert.match(printed, /does not run wpctl set-volume \(source "loud", every 5m\)\n {2}contacts a\.test \(source "a", every 5m\), sends the secret key\n {2}contacts nas\.test \(widget "h", host "nas", every 5s\), sends the secret key\n {2}\/widgets\/deep/);

  const ask = (path, { host = address.host, method = "GET", body } = {}) => new Promise((done, failed) => {
    request({ host: "127.0.0.1", port: address.port, path, method, headers: { host } }, done).on("error", failed).end(body);
  });
  const status = async (...args) => { const answer = await ask(...args); answer.resume(); return answer.statusCode; };
  const base = address.pathname;
  assert.equal(await status(base), 200);
  assert.equal(await status(base, { host: "localhost:8080" }), 200, "a forwarded port");
  assert.equal(await status(base, { host: `evil.test:${address.port}` }), 403);
  assert.equal(await status(base, { host: "127.0.0.1.evil.test" }), 403);
  assert.equal(await status("/"), 403);
  assert.equal(await status(`/${"0".repeat(48)}/events`), 403);
  assert.equal(await status("/input", { method: "POST", body: "{}" }), 403);
  assert.equal(await status(`${base}renderer/index.js`), 200);
  assert.equal(await status(`${base}shaders/common.glsl`), 200);
  assert.equal(await status(`${base}icons/Phosphor.ttf`), 200);
  assert.equal(await status(`${base}renderer/../preview.mjs`), 404);
  assert.equal(await status(`${base}icons/../../web/renderer/index.js`), 404);
  assert.equal(await status(`${base}icons/LICENSE`), 404);

  const events = await ask(`${base}events`);
  let event = "", model;
  for await (const line of lines(events)) {
    if (line.startsWith("event: ")) event = line.slice(7);
    if (line === "") event = "";
    if (!line.startsWith("data: ")) continue;
    const data = JSON.parse(line.slice(6));
    if (event === "notes") {
      assert.deepEqual(data.map((note) => note.split(":")[0]), ["error", "not run without --allow-commands", "not run without --allow-commands"]);
    } else if (data.type === "snapshot") {
      model = data;
      assert.equal(model.root.children[0].text, "one\u2028two");
      assert.equal(await status(`${base}input`, { method: "POST", body: '{\n"cmd": "key", "key": "x"}' }), 200);
    } else if (data.type === "patch") {
      assert.ok(applyPatch(model, data).ok);
      break;
    }
  }
  events.destroy();
  assert.equal(model.root.children[0].text, "x");

  preview.kill();
  assert.equal(await ended, 0);
  assert.deepEqual(readdirSync(folder).filter((name) => name.startsWith("vestal-preview-")), []);
});
