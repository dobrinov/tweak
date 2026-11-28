import { test } from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import http from "node:http";
import { fileURLToPath } from "node:url";
import WebSocket from "ws";
import { localPort, resolveProject } from "./project.js";
import { buildPrompt, runBatch } from "./agent.js";
import { startServer } from "./server.js";

const here = path.dirname(fileURLToPath(import.meta.url));
const fake = path.join(here, "fake-claude.js");

test("localPort only accepts local hosts", () => {
  assert.equal(localPort("http://localhost:3000/dashboard"), 3000);
  assert.equal(localPort("http://127.0.0.1:5173/"), 5173);
  assert.equal(localPort("http://localhost/"), 80);
  assert.equal(localPort("https://northwind.example/pricing"), null);
  assert.equal(localPort("not a url"), null);
});

test("buildPrompt includes every comment and trims long HTML", () => {
  const prompt = buildPrompt([
    { id: "a", text: "Make it red", mode: "edit", selector: "h1", html: "<h1>Hi</h1>", url: "http://localhost:3000/" },
    { id: "b", text: "Why?", mode: "ask", selector: "p", html: "x".repeat(5000), url: "http://localhost:3000/" },
  ]);
  assert.match(prompt, /<comment id="a" mode="Edit">/);
  assert.match(prompt, /<comment id="b" mode="Ask">/);
  assert.match(prompt, /…\(trimmed\)/);
});

test("runBatch reports progress then a result per comment", async () => {
  const events = [];
  await new Promise((resolve) => {
    runBatch({
      folder: here,
      claudeBin: fake,
      comments: [{ id: "a", text: "t", selector: "h1", html: "", url: "" }, { id: "b", text: "t", selector: "h2", html: "", url: "" }],
      onEvent: (ev) => {
        events.push(ev);
        if (events.filter((e) => e.type === "done").length === 2) resolve();
      },
    });
  });
  const progress = events.filter((e) => e.type === "progress");
  assert.deepEqual([...new Set(progress.map((e) => e.text))], ["Reading index.html", "Editing index.html"]);
  assert.deepEqual(events.filter((e) => e.type === "done").map((e) => e.commentId).sort(), ["a", "b"]);
});

test("runBatch marks comments failed when the agent errors", async () => {
  process.env.FAKE_CLAUDE_FAIL = "1";
  try {
    const failed = await new Promise((resolve) => {
      runBatch({
        folder: here,
        claudeBin: fake,
        comments: [{ id: "a", text: "t", selector: "h1", html: "", url: "" }],
        onEvent: (ev) => ev.type === "failed" && resolve(ev),
      });
    });
    assert.equal(failed.commentId, "a");
    assert.match(failed.reason, /error_during_execution/);
  } finally {
    delete process.env.FAKE_CLAUDE_FAIL;
  }
});

test("server resolves a localhost project and runs a batch end to end", async () => {
  // A real HTTP server in this repo stands in for the user's dev server.
  const site = http.createServer((_, res) => res.end("ok"));
  await new Promise((r) => site.listen(0, "127.0.0.1", r));
  const sitePort = site.address().port;
  const url = `http://localhost:${sitePort}/`;

  const project = await resolveProject(url);
  assert.ok(project, "project found");
  assert.equal(project.port, sitePort);
  assert.equal(project.folder, path.resolve(here, ".."));

  const wss = await startServer({
    port: 0,
    log: () => {},
    run: (opts) => runBatch({ ...opts, claudeBin: fake }),
  });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
  const got = [];
  const done = new Promise((resolve) =>
    ws.on("message", (raw) => {
      const msg = JSON.parse(raw);
      got.push(msg);
      if (msg.type === "hello") ws.send(JSON.stringify({ id: 1, type: "sendBatch", url, comments: [{ id: "x", text: "Bigger title", mode: "edit", selector: "h1", html: "<h1>Hi</h1>", url }] }));
      if (msg.type === "done") resolve();
    }),
  );
  await done;
  assert.ok(got.some((m) => m.type === "accepted" && m.replyTo === 1));
  assert.ok(got.some((m) => m.type === "progress" && m.commentId === "x"));
  ws.close();
  wss.close();
  site.close();
});

test("server refuses web page origins", async () => {
  const wss = await startServer({ port: 0, log: () => {} });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`, { origin: "https://evil.example" });
  const err = await new Promise((resolve) => ws.on("error", resolve));
  assert.match(err.message, /401|Unexpected server response/);
  wss.close();
});

test("without a project, Ask comments run in an empty folder and Edit comments fail", async () => {
  const wss = await startServer({ port: 0, log: () => {}, run: (opts) => runBatch({ ...opts, claudeBin: fake }) });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
  const url = "https://northwind.example/pricing";
  const got = [];
  await new Promise((resolve) =>
    ws.on("message", (raw) => {
      const msg = JSON.parse(raw);
      got.push(msg);
      if (msg.type === "hello")
        ws.send(JSON.stringify({ id: 1, type: "sendBatch", url, comments: [
          { id: "q", text: "How is this toggle done?", mode: "ask", selector: ".toggle", html: "<div/>", url, thread: [] },
          { id: "e", text: "Make it red", mode: "edit", selector: ".toggle", html: "<div/>", url },
        ] }));
      if (got.some((m) => m.type === "done") && got.some((m) => m.type === "failed")) resolve();
    }),
  );
  const done = got.find((m) => m.type === "done");
  assert.equal(done.commentId, "q");
  assert.match(done.answer, /tweak-ask/);
  assert.equal(got.find((m) => m.type === "failed").commentId, "e");
  ws.close();
  wss.close();
});

test("buildPrompt carries an Ask thread as a follow-up", () => {
  const prompt = buildPrompt(
    [{ id: "q", mode: "ask", text: "And on mobile?", selector: "x", html: "", url: "u", thread: [{ role: "user", text: "How?" }, { role: "agent", text: "With a transform." }] }],
    { hasCode: false },
  );
  assert.match(prompt, /no access to its source code/);
  assert.match(prompt, /User: How\?\nYour earlier answer: With a transform\.\nFollow-up: And on mobile\?/);
});

test("each mode gets only the tools it needs", async () => {
  const { toolsFor } = await import("./agent.js");
  assert.equal(toolsFor({ hasCode: false, editsAllowed: false }), "WebFetch");
  assert.equal(toolsFor({ hasCode: true, editsAllowed: false }), "Read,Glob,Grep");
  assert.equal(toolsFor({ hasCode: true, editsAllowed: true }), "Read,Edit,Write,Glob,Grep");
});

test("screenshots are saved with safe, unique names and only those can be revealed", async () => {
  const { mkdtemp, readdir } = await import("node:fs/promises");
  const os = await import("node:os");
  const { saveScreenshot, safeName, reveal } = await import("./files.js");
  const dir = await mkdtemp(path.join(os.tmpdir(), "tweak-shots-"));
  process.env.TWEAK_SAVE_DIR = dir;
  try {
    assert.equal(safeName("../../etc/passwd"), "passwd.png");
    assert.equal(safeName("div.kpi-row 2026-11-28.png"), "div.kpi-row-2026-11-28.png");
    const png = "data:image/png;base64," + Buffer.from("fake").toString("base64");
    const a = await saveScreenshot({ name: "kpi-row.png", data: png });
    const b = await saveScreenshot({ name: "kpi-row.png", data: png });
    assert.equal(path.dirname(a.path), dir);
    assert.ok(b.path.endsWith("kpi-row-2.png"));
    assert.deepEqual((await readdir(dir)).sort(), ["kpi-row-2.png", "kpi-row.png"]);
    await assert.rejects(() => saveScreenshot({ name: "x", data: "data:text/html;base64,AAAA" }));
    assert.throws(() => reveal("/etc/hosts"), /Can only show/);
  } finally {
    delete process.env.TWEAK_SAVE_DIR;
  }
});

test("retouch returns DOM operations from a run with no tools", async () => {
  const wss = await startServer({ port: 0, log: () => {}, retouch: (opts) => runRetouchFake(opts) });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
  const res = await new Promise((resolve) =>
    ws.on("message", (raw) => {
      const msg = JSON.parse(raw);
      if (msg.type === "hello") ws.send(JSON.stringify({ id: 7, type: "retouch", url: "http://x/", html: "<header><h1>Good morning</h1></header>", instruction: "Greet Maya" }));
      if (msg.replyTo === 7) resolve(msg);
    }),
  );
  assert.equal(res.type, "retouched");
  assert.deepEqual(res.ops, [{ selector: "h1", action: "setText", value: "Good morning, Maya" }]);
  assert.match(res.summary, /tools: ""/);
  ws.close();
  wss.close();
});

async function runRetouchFake(opts) {
  const { runRetouch } = await import("./agent.js");
  return runRetouch({ ...opts, claudeBin: fake });
}

test("buildPrompt includes a Build it reference", () => {
  const prompt = buildPrompt([
    {
      id: "b", mode: "edit", text: "Make our billing toggle slide like this one", selector: "body", html: "", url: "http://localhost:3000/",
      reference: { url: "https://northwind.example/pricing", selector: ".toggle", html: "<div class=\"toggle\"></div>", question: "How is this toggle done?", answer: "A sliding thumb with transform." },
    },
  ]);
  assert.match(prompt, /Reference page: https:\/\/northwind\.example\/pricing/);
  assert.match(prompt, /The user asked about it: How is this toggle done\?/);
  assert.match(prompt, /What you found then:\nA sliding thumb/);
});

test("server tells the extension to reload when a watched file changes", async () => {
  const { mkdtemp, writeFile } = await import("node:fs/promises");
  const os = await import("node:os");
  const dir = await mkdtemp(path.join(os.tmpdir(), "tweak-watch-"));
  const wss = await startServer({ port: 0, log: () => {}, watch: dir });
  const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
  const got = new Promise((resolve) => ws.on("message", (raw) => JSON.parse(raw).type === "reload" && resolve(true)));
  await new Promise((r) => ws.on("open", r));
  await new Promise((r) => setTimeout(r, 100));
  await writeFile(path.join(dir, "content.js"), "// changed");
  assert.equal(await got, true);
  ws.close();
  wss.close();
});
