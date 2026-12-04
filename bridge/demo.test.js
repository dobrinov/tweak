import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import WebSocket from "ws";

const here = path.dirname(fileURLToPath(import.meta.url));
const fake = path.join(here, "fake-claude.js");
// Demos must live in the demos folder; point it somewhere temporary before loading the modules.
const root = mkdtempSync(path.join(os.tmpdir(), "tweak-demos-"));
process.env.TWEAK_DEMOS_DIR = root;
const { buildDemoPrompt, checkScreens, assemble, isDemoFolder, runDemo } = await import("./demo.js");
const { startServer } = await import("./server.js");
const fixture = readFileSync(path.join(here, "demo", "fixture.html"), "utf8");

const recording = {
  title: "Overdue invoice",
  notes: "Show the phone part",
  steps: [
    { n: 1, t: 0, kind: "start", app: "Google Chrome", device: "web", window: "Invoices", url: "http://localhost:3000/invoices", screenshot: "step-01.png" },
    { n: 2, t: 2.1, kind: "click", app: "Google Chrome", device: "web", url: "http://localhost:3000/invoices", point: { x: 300, y: 200 },
      element: { label: "row “Acme Corp”", frame: { x: 240, y: 180, w: 600, h: 40 }, describe: "role: AXRow" }, dom: "selector: tr.acme", screenshot: "step-02.png" },
    { n: 3, t: 4, kind: "type", app: "Google Chrome", device: "web", text: "hunter2", secure: true, element: { label: "password field" } },
    { n: 4, t: 6, kind: "switchApp", app: "Simulator", device: "mobile", platform: "iOS", screenshot: "step-04.png" },
  ],
};

function demoFolder(name) {
  const dir = path.join(root, name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(path.join(dir, "steps.json"), JSON.stringify(recording));
  return dir;
}

test("the demo prompt describes every step and the contract", () => {
  const prompt = buildDemoPrompt({ recording, folder: "/tmp/d", project: "/code/app" });
  assert.match(prompt, /Write one file: \/tmp\/d\/screens\.html/);
  assert.match(prompt, /read only: never change/);
  assert.match(prompt, /Step 2 · 2\.1 s · Google Chrome, web, page http:\/\/localhost:3000\/invoices/);
  assert.match(prompt, /Clicked row “Acme Corp” at \(300, 200\) in the recorded area/);
  assert.match(prompt, /From the page \(Tweak's dev helper\):\nselector: tr\.acme/);
  assert.match(prompt, /Typed a password \(show it as dots\)/);
  assert.doesNotMatch(prompt, /hunter2/);
  assert.match(prompt, /Switched to Simulator \(the phone\)/);
  assert.match(prompt, /Notes from the user: Show the phone part/);
});

test("checkScreens and assemble", () => {
  const ok = checkScreens(fixture);
  assert.equal(ok.ok, true);
  assert.equal(ok.screens, 6);
  assert.equal(ok.steps, 6);
  assert.deepEqual(ok.missing, []);
  assert.equal(checkScreens("<p>nothing</p>").ok, false);
  assert.match(checkScreens('<template data-screen="a"></template><script type="application/json" id="tweak-flow">{nope</script>').reason, /valid JSON/);
  const html = assemble(fixture, { title: "A <b>demo</b>" });
  assert.match(html, /<title>A b>demo\/b><\/title>|<title>A /);
  assert.ok(html.includes('<template id="tweak-source">\n<style>') || html.includes('<template id="tweak-source"><style>'));
  assert.ok(!html.includes("<!--TWEAK:SCREENS-->"));
});

test("only folders in the demos folder are accepted", () => {
  assert.equal(isDemoFolder(path.join(root, "demo-1")), true);
  assert.equal(isDemoFolder(root), false);
  assert.equal(isDemoFolder(path.join(root, "a", "b")), false);
  assert.equal(isDemoFolder(path.join(root, "..", "elsewhere")), false);
  assert.equal(isDemoFolder("/etc"), false);
  assert.equal(isDemoFolder(""), false);
});

test("runDemo writes the prototype", async () => {
  const dir = demoFolder("demo-run");
  const events = [];
  await new Promise((resolve) => runDemo({ id: "demo-run", folder: dir, claudeBin: fake, onEvent: (e) => { events.push(e); if (e.type !== "progress") resolve(); } }));
  const done = events.find((e) => e.type === "done");
  assert.ok(done, JSON.stringify(events));
  assert.equal(done.title, "Chasing an overdue invoice");
  assert.ok(existsSync(done.prototype));
  assert.match(readFileSync(done.prototype, "utf8"), /data-screen="phone-pay"/);
  assert.ok(events.some((e) => e.type === "progress" && e.text === "Looking at step 01"));
  assert.ok(events.some((e) => e.type === "progress" && e.text === "Building the screens"));
});

test("runDemo fails clearly when nothing was written", async () => {
  const dir = demoFolder("demo-empty");
  process.env.FAKE_CLAUDE_NO_SCREENS = "1";
  const ev = await new Promise((resolve) => runDemo({ id: "demo-empty", folder: dir, claudeBin: fake, onEvent: (e) => e.type !== "progress" && resolve(e) }));
  delete process.env.FAKE_CLAUDE_NO_SCREENS;
  assert.equal(ev.type, "failed");
  assert.match(ev.reason, /without writing the prototype/);
});

test("buildDemo over the socket, and folders outside the demos folder are refused", async () => {
  const dir = demoFolder("demo-socket");
  const wss = await startServer({ port: 0, log: () => {}, demo: (opts) => runDemo({ ...opts, claudeBin: fake }) });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
  const got = [];
  await new Promise((resolve) =>
    ws.on("message", (raw) => {
      const msg = JSON.parse(raw);
      got.push(msg);
      if (msg.type === "hello") {
        ws.send(JSON.stringify({ id: 1, type: "buildDemo", demoId: "demo-x", folder: "/etc" }));
        ws.send(JSON.stringify({ id: 2, type: "buildDemo", demoId: "demo-socket", folder: dir }));
      }
      if (msg.type === "done") resolve();
    }),
  );
  assert.match(got.find((m) => m.replyTo === 1).message, /isn't a Tweak demo folder/);
  assert.equal(got.find((m) => m.replyTo === 2).type, "accepted");
  assert.equal(got.find((m) => m.type === "done").commentId, "demo-socket");
  ws.close();
  wss.close();
});
