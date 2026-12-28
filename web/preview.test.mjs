import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { applyPatch } from "./renderer/patch.js";

// A vestal of one text, which every key press changes.
const STUB = `#!${process.execPath}
const { createServer } = require("node:net");
const [command, ...flags] = process.argv.slice(2);
if (command === "check-config") {
  console.log(JSON.stringify(flags.includes("--commands")
    ? { commands: [{ argv: ["gh", "api"], program: "gh", trigger: 'source "prs", every 5m' }], files: [], incomplete: [],
        addresses: [{ address: "https://a.test/x", host: "a.test", secrets: ["key"], env: [], trigger: 'source "a", every 5m' }] }
    : { status: "errors", diagnostics: [{ severity: "error", pointer: "/widgets/a", message: "bad \\u001b[2J" }] }));
} else {
  if (!flags.includes("--draft")) process.exit(9);
  createServer((socket) => {
    const send = (message) => socket.write(JSON.stringify(message) + "\\n");
    socket.setEncoding("utf8").on("error", () => {}).on("data", (lines) => {
      for (const message of lines.trim().split("\\n").map(JSON.parse)) {
        if (message.cmd === "subscribe") {
          send({ type: "hello", protocol: 1 });
          send({ type: "snapshot", seq: 1, view: "main", root: { id: "main", type: "stack", children: [{ id: "main/a", type: "text", text: "before" }] } });
        } else if (message.cmd === "key") {
          send({ type: "patch", base: 1, seq: 2, ops: [{ op: "replace", id: "main/a", node: { id: "main/a", type: "text", text: message.key } }] });
        }
      }
    });
  }).listen(process.env.XDG_RUNTIME_DIR + "/vestal.sock");
}
`;

test("the preview asks for its token and its own name, and passes a key on and a patch back", { skip: process.platform === "darwin" }, async (t) => {
  const folder = mkdtempSync(join(tmpdir(), "preview-test-"));
  writeFileSync(join(folder, "vestal"), STUB);
  chmodSync(join(folder, "vestal"), 0o755);
  writeFileSync(join(folder, "draft.json"), "{}");
  const preview = spawn(process.execPath, [fileURLToPath(new URL("preview.mjs", import.meta.url)), join(folder, "draft.json"), "--vestal", join(folder, "vestal")]);
  t.after(async () => {
    const ended = new Promise((done) => preview.on("exit", done));
    preview.kill();
    await ended;
    rmSync(folder, { recursive: true, force: true });
  });
  let printed = "", address;
  for await (const line of createInterface({ input: preview.stdout })) {
    printed += `${line}\n`;
    if (line.startsWith("http:")) { address = new URL(line); break; }
  }
  assert.match(printed, /error: \/widgets\/a: bad \\u\{1b\}\[2J\n/);
  assert.match(printed, /does not run gh api \(source "prs", every 5m\)\n {2}asks a\.test, sends the secret key\n/);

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
  assert.equal(await status(`${base}renderer/../samples.js`), 404);
  assert.equal(await status(`${base}icons/LICENSE`), 404);

  const events = await ask(`${base}events`);
  let event = "", model;
  for await (const line of createInterface({ input: events })) {
    if (line.startsWith("event: ")) event = line.slice(7);
    if (line === "") event = "";
    if (!line.startsWith("data: ")) continue;
    const data = JSON.parse(line.slice(6));
    if (event === "notes") {
      assert.deepEqual(data.map((note) => note.split(":")[0]), ["error", "not run without --allow-commands"]);
    } else if (data.type === "snapshot") {
      model = data;
      assert.equal(await status(`${base}input`, { method: "POST", body: '{\n"cmd": "key", "key": "x"}' }), 200);
    } else if (data.type === "patch") {
      assert.ok(applyPatch(model, data).ok);
      break;
    }
  }
  events.destroy();
  assert.equal(model.root.children[0].text, "x");
});
