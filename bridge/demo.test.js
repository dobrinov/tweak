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

test("fetchAssets downloads what a local page loads, following its stylesheets", async () => {
  const { fetchAssets } = await import("./assets.js");
  const http = await import("node:http");
  const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><circle cx="5" cy="5" r="5"/></svg>';
  const files = {
    "/app": ["text/html", '<link rel="icon" href="/favicon.svg"><link rel="stylesheet" href="/app.css"><img src="/logo.svg"><img src="https://cdn.example/x.png">'],
    "/app.css": ["text/css", "@font-face{src:url(/fonts/brand.woff2)} .hero{background:url('/img/hero.svg')}"],
    "/favicon.svg": ["image/svg+xml", svg],
    "/logo.svg": ["image/svg+xml", svg],
    "/img/hero.svg": ["image/svg+xml", svg],
    "/fonts/brand.woff2": ["font/woff2", "wOF2fake"],
  };
  const server = http.createServer((req, res) => {
    const f = files[req.url];
    if (!f) return res.writeHead(404, { "Content-Type": "text/html" }).end("nope");
    res.writeHead(200, { "Content-Type": f[0] }).end(f[1]);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const dir = demoFolder("demo-assets");
  const manifest = await fetchAssets({ urls: [`http://localhost:${server.address().port}/app`], folder: dir });
  server.close();
  const got = manifest.map((a) => new URL(a.url).pathname).sort();
  assert.deepEqual(got, ["/favicon.svg", "/fonts/brand.woff2", "/img/hero.svg", "/logo.svg"]);
  assert.equal(manifest.find((a) => a.url.endsWith("brand.woff2")).kind, "font");
  for (const a of manifest) assert.ok(existsSync(path.join(dir, a.file)));
  assert.ok(existsSync(path.join(dir, "assets", "assets.json")));
});

test("inlineAssets embeds files from the demo folder and the project, and nothing else", async () => {
  const { inlineAssets } = await import("./assets.js");
  const dir = demoFolder("demo-inline");
  const project = mkdtempSync(path.join(os.tmpdir(), "tweak-project-"));
  mkdirSync(path.join(dir, "assets"), { recursive: true });
  writeFileSync(path.join(dir, "assets", "logo.svg"), "<svg/>");
  writeFileSync(path.join(project, "font.woff2"), "font");
  const html = `<img src="asset:assets/logo.svg"><style>@font-face{src:url(asset:${project}/font.woff2)}</style><img src="asset:/etc/hosts"><img src="asset:../../x.png">`;
  const { html: out, inlined, missing } = inlineAssets(html, { folder: dir, project });
  assert.equal(inlined, 2);
  assert.match(out, /src="data:image\/svg\+xml;base64,/);
  assert.match(out, /url\(data:font\/woff2;base64,/);
  assert.deepEqual(missing, ["/etc/hosts", "../../x.png"]);
  assert.doesNotMatch(out, /asset:/);
});

test("asset:crop cuts pixels out of a step's screenshot", { skip: process.platform !== "darwin" }, async () => {
  const { inlineAssets, pngSize } = await import("./assets.js");
  const dir = demoFolder("demo-crop");
  // A real PNG to crop: the player's logo is SVG, so make one with sips from the fixture's tiny PNG data.
  const pixel = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=", "base64");
  writeFileSync(path.join(dir, "one.png"), pixel);
  const { execFileSync } = await import("node:child_process");
  execFileSync("sips", ["-z", "40", "60", path.join(dir, "one.png"), "--out", path.join(dir, "step-01.png")], { stdio: "ignore" });
  assert.deepEqual(pngSize(path.join(dir, "step-01.png")), { width: 60, height: 40 });
  const { html, missing } = inlineAssets('<img src="asset:crop:step-01.png:10,5,20,10">', { folder: dir });
  assert.deepEqual(missing, []);
  const b64 = html.match(/base64,([^"]+)/)[1];
  const out = path.join(dir, "out.png");
  writeFileSync(out, Buffer.from(b64, "base64"));
  assert.deepEqual(pngSize(out), { width: 20, height: 10 });
});
