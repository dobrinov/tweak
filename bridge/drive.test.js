import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";
import WebSocket from "ws";

const root = mkdtempSync(path.join(os.tmpdir(), "tweak-drive-"));
process.env.TWEAK_DEMOS_DIR = root;
const { DriveEndpoint, allowedHosts, buildDrivePrompt, runDrive } = await import("./drive.js");
const { buildDemoPrompt } = await import("./demo.js");
const { startServer } = await import("./server.js");
const fake = fileURLToPath(new URL("./fake-claude.js", import.meta.url));

/** A bridge, and a stand-in for the Mac app that answers actions with `answer`. */
async function setup(name, { answer, env = {} } = {}) {
  const folder = path.join(root, name);
  mkdirSync(folder);
  Object.assign(process.env, env);
  const wss = await startServer({ port: 0, log: () => {}, drive: (o) => runDrive({ ...o, claudeBin: fake }) });
  const port = wss.address().port;
  const ws = new WebSocket(`ws://127.0.0.1:${port}`);
  const got = [];
  const waiting = [];
  ws.on("message", (raw) => {
    const m = JSON.parse(raw);
    got.push(m);
    if (m.type === "driveAct" && answer) ws.send(JSON.stringify({ type: "driveResult", callId: m.callId, ...answer(m) }));
    for (const w of [...waiting]) if (w.match(m)) w.resolve(m);
  });
  const next = (match) => got.find(match) || new Promise((resolve) => waiting.push({ match, resolve }));
  await next((m) => m.type === "hello");
  return {
    folder,
    port,
    ws,
    got,
    next,
    send: (m) => ws.send(JSON.stringify(m)),
    close: () => {
      for (const k of Object.keys(env)) delete process.env[k];
      ws.terminate();
      wss.close();
    },
  };
}

test("Claude's actions go to the Mac app and come back with the picture", async () => {
  const b = await setup("demo-go", { answer: (m) => ({ text: `did ${m.name}`, image: "AAAA" }) });
  b.send({ id: "1", type: "driveDemo", demoId: "demo-go", folder: b.folder, instruction: "show an invoice", url: "https://app.example/", targets: [{ app: "Chrome", device: "web" }] });
  const end = await b.next((m) => m.type === "driven");
  assert.equal(end.finished, true);
  assert.equal(end.summary, "true · text,image"); // the other site was refused, the click came back with its picture
  assert.deepEqual(b.got.filter((m) => m.type === "driveAct").map((m) => m.name), ["look", "click"]);
  assert.ok(b.got.some((m) => m.type === "driveProgress" && m.text === "Open the invoice"));
  b.close();
});

test("stopping ends the run, and only one runs at a time", async () => {
  const b = await setup("demo-stop", { answer: () => ({ text: "ok" }), env: { FAKE_CLAUDE_HANG: "1" } });
  const start = { type: "driveDemo", demoId: "demo-stop", folder: b.folder, instruction: "show an invoice" };
  b.send({ id: "1", ...start });
  await b.next((m) => m.type === "driveAct" && m.name === "click");
  b.send({ id: "2", ...start });
  assert.match((await b.next((m) => m.replyTo === "2")).message, /already/);
  b.send({ id: "3", type: "driveStop" });
  const end = await b.next((m) => m.type === "driven");
  assert.equal(end.finished, false);
  b.close();
});

test("two starts at the same moment: only the first runs", async () => {
  const b = await setup("demo-twice", { answer: () => ({ text: "ok" }) });
  const start = { type: "driveDemo", demoId: "demo-twice", folder: b.folder, instruction: "show an invoice", url: "http://localhost:1/" };
  b.send({ id: "1", ...start });
  b.send({ id: "2", ...start });
  assert.match((await b.next((m) => m.replyTo === "2")).message, /already/);
  assert.equal((await b.next((m) => m.type === "driven")).finished, true);
  assert.equal(b.got.filter((m) => m.type === "driven").length, 1);
  b.close();
});

test("an instruction and a demo folder are required", async () => {
  const b = await setup("demo-no");
  b.send({ id: "1", type: "driveDemo", demoId: "x", folder: "/etc", instruction: "hi" });
  b.send({ id: "2", type: "driveDemo", demoId: "x", folder: b.folder, instruction: "  " });
  assert.match((await b.next((m) => m.replyTo === "1")).message, /demo folder/);
  assert.match((await b.next((m) => m.replyTo === "2")).message, /what the demo should show/);
  b.close();
});

test("the tools' address is secret, closed to web pages, and gone afterwards", async () => {
  const b = await setup("demo-door");
  const post = (p, headers = {}) => fetch(`http://127.0.0.1:${b.port}${p}`, { method: "POST", headers, body: '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' });
  assert.equal((await post("/drive/guess")).status, 404);
  const { createServer } = await import("node:http");
  const endpoint = new DriveEndpoint();
  const run = endpoint.open(async () => ({ text: "ok" }));
  const server = createServer((q, s) => endpoint.handle(q, s) || s.writeHead(404).end());
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const at = (headers) => fetch(`http://127.0.0.1:${server.address().port}${run.path}`, { method: "POST", headers, body: '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' });
  assert.ok((await (await at()).json()).result.tools.length > 5);
  assert.equal((await at({ Origin: "http://localhost:3000" })).status, 404);
  run.close();
  assert.equal((await at()).status, 404);
  server.close();
  b.close();
});

test("only the demo's site and sites the user named may be opened", () => {
  const hosts = allowedHosts({ instruction: "open stripe.com/pricing, then https://www.docs.example:8080/a", url: "http://localhost:3000/x" });
  assert.deepEqual([...hosts].sort(), ["docs.example:8080", "localhost:3000", "stripe.com"]);
  assert.equal(allowedHosts({ instruction: "add 3 items. Then pay", url: "file:///etc/passwd" }).size, 0);
});

test("prompts carry the instruction and the captions", () => {
  assert.match(buildDrivePrompt({ instruction: "pay an invoice", targets: [{ app: "Simulator", device: "mobile" }] }), /pay an invoice[\s\S]*Simulator \(a phone\)/);
  const p = buildDemoPrompt({ folder: root, recording: { instruction: "pay an invoice", steps: [{ n: 1, kind: "click", app: "Chrome", device: "web", caption: "Open it" }] } });
  assert.match(p, /Claude did this demo[\s\S]*pay an invoice/);
  assert.match(p, /Caption suggested while doing it: Open it/);
});
