import { test } from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import http from "node:http";
import { fileURLToPath } from "node:url";
import WebSocket from "ws";
import { listenerFor, localPort, resolveProject } from "./project.js";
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

test("with two servers on a port, the page belongs to the one on its address", async () => {
  const both = [{ pid: 1, address: "*" }, { pid: 2, address: "127.0.0.1" }];
  assert.equal(listenerFor("127.0.0.1", both), 2);
  assert.equal(listenerFor("localhost", both), 2);
  assert.equal(listenerFor("[::1]", both), 1);
  assert.equal(listenerFor("localhost", [{ pid: 3, address: "[::1]" }, both[0]]), 3);
  assert.equal(listenerFor("localhost", []), null);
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

test("buildPrompt describes an area comment by what is visible in the box", () => {
  const prompt = buildPrompt([
    {
      id: "a",
      text: "Tighten this up",
      mode: "edit",
      selector: "main > section",
      html: "",
      url: "http://localhost:3000/",
      area: {
        dx: 10,
        dy: 20,
        width: 300,
        height: 120,
        viewport: { width: 1280, height: 800, x: 40, y: 200 },
        items: [{ selector: "main > section > h2", html: "<h2>Plans</h2>" }],
        partly: [{ selector: "main > section > ul", tag: "ul", share: 40 }],
        text: "Plans Starter",
      },
    },
  ]);
  assert.match(prompt, /Area: a 300×120 px box at \(40, 200\) in a 1280×800 px browser window/);
  assert.match(prompt, /Smallest element holding the box: main > section/);
  assert.match(prompt, /- main > section > h2\n<h2>Plans<\/h2>/);
  assert.match(prompt, /Partly inside the box: main > section > ul \(40% of the box\)/);
  assert.match(prompt, /Text visible in the box: "Plans Starter"/);
  assert.doesNotMatch(prompt, /Element HTML/);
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

test("the bridge serves the playground and treats it as a project", async () => {
  const { mkdtemp, readFile, writeFile } = await import("node:fs/promises");
  const os = await import("node:os");
  const dir = path.join(await mkdtemp(path.join(os.tmpdir(), "tweak-pg-")), "playground");
  const wss = await startServer({ port: 0, log: () => {}, playground: dir });
  const port = wss.address().port;
  const get = (p) =>
    new Promise((resolve) => http.get(`http://127.0.0.1:${port}${p}`, (res) => {
      let body = "";
      res.on("data", (d) => (body += d));
      res.on("end", () => resolve({ status: res.statusCode, type: res.headers["content-type"], body }));
    }));

  const index = await get("/playground/");
  assert.equal(index.status, 200);
  assert.match(index.type, /text\/html/);
  assert.match(index.body, /Fieldnotes/);
  assert.match((await get("/playground/components/Hero.js")).type, /javascript/);
  assert.equal((await get("/playground/.git/config")).status, 404);
  assert.equal((await get("/playground/..%2F..%2Fetc%2Fpasswd")).status, 404);
  assert.equal((await get("/elsewhere")).status, 404);

  const ws = new WebSocket(`ws://127.0.0.1:${port}`);
  await new Promise((r) => ws.once("open", r));
  const ask = (msg) => new Promise((resolve) => {
    ws.on("message", function on(raw) {
      const m = JSON.parse(raw);
      if (m.replyTo === msg.id) { ws.off("message", on); resolve(m); }
    });
    ws.send(JSON.stringify(msg));
  });
  const { project } = await ask({ id: 1, type: "resolveProject", url: `http://127.0.0.1:${port}/playground/` });
  assert.equal(project.folder, dir);
  assert.equal(project.playground, true);

  await writeFile(path.join(dir, "styles.css"), "changed");
  assert.equal((await ask({ id: 2, type: "playgroundReset" })).type, "ok");
  assert.notEqual(await readFile(path.join(dir, "styles.css"), "utf8"), "changed");
  ws.close();
  wss.close();
});

test("Mac app comments: accessibility info, screenshot and --add-dir", async () => {
  const { buildPrompt, toolsFor } = await import("./agent.js");
  const prompt = buildPrompt([{ id: "m1", mode: "ask", source: "mac", app: "Simulator", window: "iPhone 16", html: "AXButton “Pay”", text: "what is this?", screenshot: "/tmp/shots/m1.png" }]);
  assert.match(prompt, /Tweak Mac app in Simulator, window "iPhone 16"/);
  assert.match(prompt, /AXButton “Pay”/);
  assert.match(prompt, /read it to see\): \/tmp\/shots\/m1.png/);
  assert.equal(toolsFor({ hasCode: false, editsAllowed: false, images: true }), "WebFetch,Read");
});

test("local pages connect only as the dev helper, and answer inspect requests", async () => {
  const wss = await startServer({ port: 0, log: () => {} });
  const port = wss.address().port;
  const res = await fetch(`http://127.0.0.1:${port}/tweak.js`);
  assert.equal(res.status, 200);
  const script = await res.text();
  assert.match(script, /__tweakHelper/);
  assert.match(script, /__tweakInspect = /);

  const open = (ws) => new Promise((r) => ws.once("open", r));
  const next = (ws, pred) => new Promise((r) => ws.on("message", (raw) => { const m = JSON.parse(raw); if (pred(m)) r(m); }));

  // A page on localhost:5173 runs the helper.
  const page = new WebSocket(`ws://127.0.0.1:${port}`, { origin: "http://localhost:5173" });
  await open(page);
  page.on("message", (raw) => {
    const m = JSON.parse(raw);
    if (m.type === "inspect") page.send(JSON.stringify({ type: "inspectResult", requestId: m.requestId, found: true, selector: "button.pay", component: "PayButton", source: { file: "src/InvoiceFooter.tsx", line: 41 }, seen: m.rect }));
  });
  page.send(JSON.stringify({ type: "helperHello", url: "http://localhost:5173/invoices/1", visible: true, focused: true }));

  // It may not run the agent.
  page.send(JSON.stringify({ id: 9, type: "sendBatch", url: "http://localhost:5173/", comments: [{ id: "x", mode: "edit", text: "rm -rf" }] }));
  const refused = await next(page, (m) => m.type === "error");
  assert.match(refused.message, /only answer/);

  // The Mac app (no Origin) asks what's at a spot on that page.
  const app = new WebSocket(`ws://127.0.0.1:${port}`);
  await open(app);
  const answer = next(app, (m) => m.type === "inspected");
  app.send(JSON.stringify({ id: 1, type: "inspect", url: "http://localhost:5173/invoices/1", rect: { x: 10, y: 20, width: 80, height: 30 } }));
  const got = await answer;
  assert.equal(got.found, true);
  assert.equal(got.component, "PayButton");
  assert.deepEqual(got.seen, { x: 10, y: 20, width: 80, height: 30 });
  assert.equal(got.helpers, 1);

  // No helper on another port.
  const none = next(app, (m) => m.type === "inspected" && m.replyTo === 2);
  app.send(JSON.stringify({ id: 2, type: "inspect", url: "http://localhost:3000/", rect: { x: 0, y: 0, width: 1, height: 1 } }));
  assert.deepEqual({ found: (await none).found, helpers: (await none).helpers }, { found: false, helpers: 0 });

  page.close();
  app.close();
  wss.close();
});

test("a browser that comes with Tweak answers for any page, and shares its comments with the Mac app", async () => {
  const wss = await startServer({
    port: 0,
    log: () => {},
    run: ({ comments, onEvent }) => {
      setImmediate(() => onEvent({ type: "done", commentId: comments[0].id, summary: "Yes.", answer: "Yes.", files: [] }));
      return { stop() {} };
    },
  });
  const connect = async (origin) => {
    const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`, origin ? { origin } : {});
    ws.got = [];
    ws.on("message", (raw) => ws.got.push(JSON.parse(raw)));
    await new Promise((r) => ws.once("open", r));
    ws.say = (msg) => ws.send(JSON.stringify(msg));
    ws.wait = async (pred) => {
      for (let i = 0; i < 200; i += 1) {
        const m = ws.got.find(pred);
        if (m) return m;
        await new Promise((r) => setTimeout(r, 10));
      }
      throw new Error("no such message");
    };
    return ws;
  };
  const app = await connect();
  const circle = await connect("chrome-extension://circle");
  const chrome = await connect("chrome-extension://chrome");
  circle.say({ type: "browserHello", browser: "circle" });
  let knows = true;
  circle.on("message", (raw) => {
    const m = JSON.parse(raw);
    if (m.type === "inspect") circle.say({ type: "inspectResult", requestId: m.requestId, found: knows, selector: "h1", seen: [m.url, m.rect, m.page] });
  });
  const rect = { x: 1, y: 2, width: 3, height: 4 };
  const page = { x: 0, y: 0, width: 900, height: 700 };
  const ask = { type: "inspect", url: "https://shop.example/", rect, page };

  app.say({ ...ask, id: 1, browser: "circle" });
  const found = await app.wait((m) => m.replyTo === 1);
  assert.deepEqual([found.found, found.via, found.seen], [true, "circle", ["https://shop.example/", rect, page]]);
  assert.ok(!chrome.got.some((m) => m.type === "inspect"));

  knows = false;
  app.say({ ...ask, id: 2, browser: "circle" });
  const nothing = await app.wait((m) => m.replyTo === 2);
  assert.deepEqual([nothing.found, nothing.via], [false, "circle"]);

  // Another browser: nobody to ask, and no port to look for a helper on.
  app.say({ ...ask, id: 3 });
  const nobody = await app.wait((m) => m.replyTo === 3);
  assert.deepEqual([nobody.found, nobody.via, nobody.helpers], [false, undefined, 0]);

  // A comment sent in the browser reaches the app before its result does.
  circle.say({ type: "sendBatch", id: 1, noProject: true, url: "https://shop.example/", comments: [{ id: "c1", mode: "ask", text: "Why?", selector: "h1", html: "<h1>" }] });
  await app.wait((m) => m.type === "done" && m.commentId === "c1");
  const about = app.got.filter((m) => m.type === "sent" || m.commentId === "c1");
  assert.deepEqual(about.map((m) => m.type), ["sent", "done"]);
  assert.deepEqual([about[0].browser, about[0].comments[0].text, about[0].comments[0].url], ["circle", "Why?", "https://shop.example/"]);
  assert.ok(!circle.got.some((m) => m.type === "sent"));

  // Done with it in one place is done with it in the other; the sender isn't told.
  app.say({ type: "resolved", commentId: "c1", resolved: false });
  assert.equal((await circle.wait((m) => m.type === "resolved")).resolved, false);
  circle.say({ type: "resolved", commentId: "c1" });
  assert.equal((await app.wait((m) => m.type === "resolved")).resolved, true);
  assert.equal(app.got.filter((m) => m.type === "resolved").length, 1);

  for (const ws of [app, circle, chrome]) ws.close();
  wss.close();
});

test("after a reconnect, sync tells the app what happened to its comments", async () => {
  let finish;
  const wss = await startServer({
    port: 0,
    log: () => {},
    run: ({ comments, onEvent }) => {
      if (comments[0].id === "bad") throw new Error("no agent");
      finish = () => onEvent({ type: "done", commentId: comments[0].id, summary: "Yes.", answer: "**Yes.**", files: [] });
      return { stop() {} };
    },
  });
  const connect = async () => {
    const ws = new WebSocket(`ws://127.0.0.1:${wss.address().port}`);
    await new Promise((r) => ws.once("open", r));
    const ask = (msg) => new Promise((resolve) => {
      ws.on("message", function on(raw) {
        const m = JSON.parse(raw);
        if (m.replyTo === msg.id) { ws.off("message", on); resolve(m); }
      });
      ws.send(JSON.stringify(msg));
    });
    return { ws, ask };
  };

  const first = await connect();
  const sent = await first.ask({ id: 1, type: "sendBatch", noProject: true, comments: [{ id: "q", mode: "ask", text: "?", html: "" }] });
  assert.equal(sent.type, "accepted");
  assert.deepEqual((await first.ask({ id: 2, type: "sync", ids: ["q", "lost"] })).comments, { q: { state: "running" }, lost: { state: "unknown" } });

  // The connection drops, and the answer arrives while nobody is listening.
  first.ws.terminate();
  finish();
  const second = await connect();
  const { comments } = await second.ask({ id: 1, type: "sync", ids: ["q"] });
  assert.equal(comments.q.state, "finished");
  assert.equal(comments.q.event.type, "done");
  assert.equal(comments.q.event.answer, "**Yes.**");

  // Accepted, but the agent can't start: that's a result too, not silence.
  const failed = new Promise((r) => second.ws.on("message", (raw) => { const m = JSON.parse(raw); if (m.type === "failed") r(m); }));
  await second.ask({ id: 2, type: "sendBatch", noProject: true, comments: [{ id: "bad", mode: "ask", text: "?", html: "" }] });
  assert.match((await failed).reason, /no agent/);
  assert.equal((await second.ask({ id: 3, type: "sync", ids: ["bad"] })).comments.bad.state, "finished");
  second.ws.close();
  wss.close();
});
