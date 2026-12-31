// WebSocket server the extension connects to. Binds to loopback only and refuses
// connections from web pages (only chrome-extension:// origins, or local tools with no Origin).
import { WebSocketServer } from "ws";
import http from "node:http";
import { mkdirSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";
import { resolveProject, localPort, projectForFolder } from "./project.js";
import { PLAYGROUND_DIR, ensurePlayground, resetPlayground, servePlayground } from "./playground.js";
import { runBatch, runRetouch } from "./agent.js";
import { runDemo, isDemoFolder } from "./demo.js";
import { DriveEndpoint, runDrive } from "./drive.js";
import { saveScreenshot, reveal } from "./files.js";
import { watchFolder } from "./watch.js";

export const DEFAULT_PORT = 47321;
const HELPER = fileURLToPath(new URL("./helper.js", import.meta.url));
const INSPECTOR = fileURLToPath(new URL("../extension/inspect.js", import.meta.url));
const INSPECT_TIMEOUT = 700;
const STARTED = Date.now();
const MAX_OUTCOMES = 500;
const ACT_TIMEOUT = 45_000; // one action in the Mac app, including waiting for the app to settle

// Pages on your own machine may connect, but only as the dev helper (see helper.js):
// they can answer "what's here?" and nothing else. Other websites are refused.
export function isLocalPage(origin) {
  try {
    const u = new URL(origin);
    return (u.protocol === "http:" || u.protocol === "https:") && ["localhost", "127.0.0.1", "[::1]"].includes(u.hostname);
  } catch {
    return false;
  }
}
const HELPER_MESSAGES = new Set(["helperHello", "inspectResult", "pong"]);
const VERSION = "0.9.0";
// Ask comments on sites without a project run here: an empty folder, so the agent has no code to read.
const ASK_FOLDER = path.join(os.tmpdir(), "tweak-ask");

export function startServer({ port = DEFAULT_PORT, log = console.log, run = runBatch, retouch = runRetouch, demo = runDemo, drive = runDrive, watch, playground = PLAYGROUND_DIR } = {}) {
  const endpoint = new DriveEndpoint();
  // Plain HTTP on the same port serves the practice app at /playground/ (GET only),
  // and the tools of a demo Claude is doing at /drive/<secret>.
  const server = http.createServer((req, res) => {
    if (endpoint.handle(req, res)) return;
    if (req.method === "GET" && new URL(req.url, "http://localhost").pathname === "/tweak.js") {
      res.writeHead(200, { "Content-Type": "text/javascript; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" });
      return res.end(readFileSync(INSPECTOR) + "\n" + readFileSync(HELPER));
    }
    servePlayground(req, res, playground).catch(() => res.writeHead(500).end());
  });
  const wss = new WebSocketServer({
    server,
    verifyClient: ({ origin }) => !origin || origin.startsWith("chrome-extension://") || isLocalPage(origin),
  });
  const helpers = new Map(); // ws -> {port, url, active}
  const inspecting = new Map(); // requestId -> {resolve}
  let inspectId = 0;

  // What's at a spot on the screen? A browser that comes with Tweak (Circle) can tell for
  // any page. Otherwise the helpers on the page's port are asked.
  const inspect = async (msg) => {
    const browsers = msg.browser ? [...wss.clients].filter((c) => c.readyState === c.OPEN && c.browser === msg.browser) : [];
    if (browsers.length) {
      const result = await ask(browsers, msg);
      if (result.found) return { ...result, via: msg.browser };
    }
    const port = localPort(msg.url);
    const pages = port ? [...helpers].filter(([, h]) => h.port === port).sort((a, b) => b[1].active - a[1].active) : [];
    const result = await ask(pages.map(([ws]) => ws), msg);
    // Such a browser doesn't need the helper, so don't suggest adding it.
    return browsers.length ? { ...result, via: msg.browser } : result;
  };

  // The first one that finds something wins.
  const ask = (candidates, msg) => {
    if (!candidates.length) return Promise.resolve({ found: false, helpers: 0 });
    return new Promise((resolve) => {
      let left = candidates.length;
      const ids = [];
      const finish = (result) => {
        for (const id of ids) inspecting.delete(id);
        clearTimeout(timer);
        resolve({ ...result, helpers: candidates.length });
      };
      const timer = setTimeout(() => finish({ found: false, reason: "timeout" }), INSPECT_TIMEOUT);
      for (const ws of candidates) {
        const requestId = `i${++inspectId}`;
        ids.push(requestId);
        inspecting.set(requestId, (result) => {
          if (result.found) finish(result);
          else if (--left === 0) finish(result);
        });
        ws.send(JSON.stringify({ type: "inspect", requestId, url: msg.url, rect: msg.rect, page: msg.page, area: Boolean(msg.area) }));
      }
    });
  };

  const helperConnection = (ws, origin) => {
    const port = localPort(origin);
    helpers.set(ws, { port, url: origin, active: Date.now() });
    ws.send(JSON.stringify({ type: "hello", version: VERSION, role: "helper" }));
    const ping = setInterval(() => ws.readyState === ws.OPEN && ws.send(JSON.stringify({ type: "ping" })), 20000);
    ws.on("close", () => {
      clearInterval(ping);
      helpers.delete(ws);
    });
    ws.on("message", (raw) => {
      let msg;
      try {
        msg = JSON.parse(raw);
      } catch {
        return;
      }
      if (!HELPER_MESSAGES.has(msg.type)) return ws.send(JSON.stringify({ type: "error", replyTo: msg.id, message: "Pages can only answer Tweak's questions." }));
      const h = helpers.get(ws);
      if (msg.type === "helperHello" && h) {
        h.url = String(msg.url || origin).slice(0, 2000);
        if (msg.visible !== false) h.active = Date.now() + (msg.focused ? 1 : 0);
      }
      if (msg.type === "inspectResult") {
        const done = inspecting.get(msg.requestId);
        if (!done) return;
        const { type: _t, requestId: _r, ...result } = msg;
        done(result);
      }
    });
  };
  wss.on("close", () => server.close());
  const running = new Map(); // commentId -> {stop, folder}
  // commentId -> {state: "running"} or {state: "finished", event}: what "sync" answers with, so an
  // app that lost its connection learns what it missed.
  const outcomes = new Map();
  const remember = (id, outcome) => {
    outcomes.delete(id); // re-added last, so the oldest go first
    outcomes.set(id, outcome);
    if (outcomes.size > MAX_OUTCOMES) outcomes.delete(outcomes.keys().next().value);
  };

  // A page served by this bridge is the playground; anything else is looked up by its port.
  const projectFor = async (url) => {
    if (localPort(url) !== server.address()?.port) return resolveProject(url);
    await ensurePlayground(playground);
    return { name: "tweak-playground", folder: playground, servedFrom: playground, branch: "main", port: server.address().port, playground: true };
  };

  wss.on("connection", (ws, req) => {
    const origin = req.headers.origin;
    if (origin && isLocalPage(origin)) return helperConnection(ws, origin);
    const send = (msg) => ws.readyState === ws.OPEN && ws.send(JSON.stringify(msg));
    const broadcast = (msg) => {
      if (msg.type === "done" || msg.type === "failed") remember(msg.commentId, { state: "finished", event: msg });
      for (const client of wss.clients) if (client.readyState === client.OPEN) client.send(JSON.stringify(msg));
    };
    const others = (msg) => {
      for (const client of wss.clients) if (client !== ws && client.readyState === client.OPEN && !helpers.has(client)) client.send(JSON.stringify(msg));
    };
    // pid, folder and start time let the Mac app spot a bridge left over from an older build of itself.
    send({ type: "hello", version: VERSION, agent: "Claude Code", pid: process.pid, dir: path.dirname(HELPER), started: STARTED });
    const ping = setInterval(() => send({ type: "ping" }), 20000);
    // A demo Claude is doing for this app, and the actions it's waiting for. It ends with the connection.
    let driving = null;
    const acting = new Map(); // callId -> resolve
    ws.on("close", () => {
      clearInterval(ping);
      driving?.stop();
    });

    ws.on("message", async (raw) => {
      let msg;
      try {
        msg = JSON.parse(raw);
      } catch {
        return;
      }
      let accepted = false;
      const reply = (body) => {
        if (body.type === "accepted") accepted = true;
        send({ ...body, replyTo: msg.id });
      };
      // Known from the moment it arrives, before looking up its project.
      const starting = msg.type === "sendBatch" ? (msg.comments || []).map((c) => c.id) : msg.type === "buildDemo" ? [String(msg.demoId || "")] : [];
      for (const id of starting) remember(id, { state: "running" });
      try {
        switch (msg.type) {
          case "resolveProject": {
            reply({ type: "project", project: msg.folder ? await projectForFolder(msg.folder) : await projectFor(msg.url) });
            break;
          }
          case "sendBatch": {
            // The Mac app may name the folder itself (a project picked for a native app).
            const project = msg.noProject ? null : msg.folder ? await projectForFolder(msg.folder) : await projectFor(msg.url);
            let comments = msg.comments;
            // The Mac app lists what was asked in the browser too.
            if (origin) {
              others({
                type: "sent",
                browser: ws.browser || null,
                project: project && { name: project.name, folder: project.folder },
                comments: comments.map(({ id, text, mode, selector, url, thread }) => ({ id, text, mode, selector, url: url || msg.url, thread })),
              });
            }
            if (!project) {
              const edits = comments.filter((c) => c.mode !== "ask");
              for (const c of edits) broadcast({ type: "failed", commentId: c.id, reason: "This site isn't running on your machine, so there is no code to edit. Switch the comment to Ask." });
              comments = comments.filter((c) => c.mode === "ask");
              if (!comments.length) {
                reply({ type: "error", message: "No project for this site." });
                break;
              }
              mkdirSync(ASK_FOLDER, { recursive: true });
            }
            const folder = project ? project.folder : ASK_FOLDER;
            log(`batch: ${comments.length} comment(s) → ${project ? folder : "no project (Ask only)"}`);
            reply({ type: "accepted", project });
            const runner = run({
              folder,
              hasCode: Boolean(project),
              comments,
              onEvent: (ev) => {
                if (ev.type !== "progress") {
                  running.delete(ev.commentId);
                  log(`${ev.type}: ${ev.commentId} ${ev.summary || ev.reason || ""}`);
                }
                broadcast(ev);
              },
            });
            for (const c of comments) running.set(c.id, { stop: () => runner.stop(), folder });
            break;
          }
          case "buildDemo": {
            // A recorded demo (from the Mac app) becomes a clickable prototype.
            if (!isDemoFolder(msg.folder)) {
              outcomes.delete(String(msg.demoId || ""));
              reply({ type: "error", message: "That isn't a Tweak demo folder." });
              break;
            }
            let project = null;
            try {
              project = msg.projectFolder ? await projectForFolder(msg.projectFolder) : msg.url ? await projectFor(msg.url) : null;
            } catch {}
            const id = String(msg.demoId || "");
            log(`demo: ${id} → ${msg.folder}${project ? ` (reading ${project.folder})` : ""}`);
            reply({ type: "accepted", project });
            const runner = demo({
              id,
              folder: msg.folder,
              project: project?.folder,
              onEvent: (ev) => {
                if (ev.type !== "progress") {
                  running.delete(id);
                  log(`${ev.type}: ${id} ${ev.summary || ev.reason || ""}`);
                }
                broadcast(ev);
              },
            });
            running.set(id, { stop: () => runner.stop(), folder: msg.folder });
            break;
          }
          case "driveDemo": {
            // Claude does the demo itself, from an instruction, while the Mac app records it.
            const instruction = String(msg.instruction || "").trim();
            if (!isDemoFolder(msg.folder) || !instruction) {
              reply({ type: "error", message: instruction ? "That isn't a Tweak demo folder." : "Say what the demo should show." });
              break;
            }
            if (driving) {
              reply({ type: "error", message: "Claude is already doing a demo." });
              break;
            }
            driving = { stop() {} }; // taken, while its project is looked up
            let project = null;
            try {
              project = msg.url ? await projectFor(msg.url) : null;
            } catch {}
            if (ws.readyState !== ws.OPEN) break;
            const demoId = String(msg.demoId || "");
            let calls = 0;
            log(`drive: ${demoId}${project ? ` (reading ${project.folder})` : ""}`);
            driving = drive({
              folder: msg.folder,
              project: project?.folder,
              instruction,
              targets: Array.isArray(msg.targets) ? msg.targets : [],
              url: msg.url,
              endpoint,
              base: `http://127.0.0.1:${server.address().port}`,
              act: (name, args) =>
                new Promise((resolve) => {
                  const callId = `${demoId}-${++calls}`;
                  const done = (r) => {
                    clearTimeout(timer);
                    acting.delete(callId);
                    resolve(r);
                  };
                  const timer = setTimeout(() => done({ error: "The app didn't answer in time. Look again." }), ACT_TIMEOUT);
                  acting.set(callId, done);
                  send({ type: "driveAct", demoId, callId, name, args });
                }),
              onProgress: (text) => send({ type: "driveProgress", demoId, text }),
              onEnd: (result) => {
                driving = null;
                for (const done of [...acting.values()]) done({ error: "The demo was stopped." });
                log(`driven: ${demoId} ${result.finished ? "finished" : "stopped"}: ${result.summary}`);
                send({ type: "driven", demoId, ...result });
              },
            });
            reply({ type: "accepted", project });
            break;
          }
          case "driveResult": {
            acting.get(msg.callId)?.({ text: msg.text, image: msg.image, error: msg.error });
            break;
          }
          case "driveStop": {
            driving?.stop();
            reply({ type: "ok" });
            break;
          }
          case "retouch": {
            mkdirSync(ASK_FOLDER, { recursive: true });
            log(`retouch: ${msg.instruction}`);
            retouch({
              folder: ASK_FOLDER,
              request: { url: msg.url, html: msg.html, instruction: msg.instruction },
              onDone: (res) => reply(res.ok ? { type: "retouched", ops: res.ops, summary: res.summary } : { type: "error", message: res.reason }),
            });
            break;
          }
          case "saveScreenshot": {
            const { path: file, folder } = await saveScreenshot(msg);
            log(`screenshot: ${file}`);
            reply({ type: "saved", path: file, folder });
            break;
          }
          case "reveal": {
            reveal(msg.path);
            reply({ type: "ok" });
            break;
          }
          case "sync": {
            // After a reconnect: how are these comments doing? "unknown" never got here.
            const ids = Array.isArray(msg.ids) ? msg.ids : [];
            reply({ type: "synced", comments: Object.fromEntries(ids.map((id) => [id, outcomes.get(id) || { state: "unknown" }])) });
            break;
          }
          case "stop": {
            running.get(msg.commentId)?.stop();
            reply({ type: "ok" });
            break;
          }
          case "playgroundReset": {
            for (const [, r] of running) if (r.folder === playground) r.stop();
            await resetPlayground(playground);
            log(`playground reset: ${playground}`);
            reply({ type: "ok" });
            break;
          }
          case "inspect": {
            reply({ type: "inspected", ...(await inspect(msg)) });
            break;
          }
          case "browserHello": {
            ws.browser = String(msg.browser || "").slice(0, 40);
            break;
          }
          case "inspectResult": {
            const { type: _t, requestId, ...result } = msg;
            inspecting.get(requestId)?.(result);
            break;
          }
          case "resolved": {
            // Done with a comment, in the browser or in the Mac app: the other one hears of it.
            others({ type: "resolved", commentId: msg.commentId, resolved: msg.resolved !== false });
            break;
          }
          case "pong":
            break;
          default:
            reply({ type: "error", message: `Unknown message type: ${msg.type}` });
        }
      } catch (err) {
        for (const id of starting) {
          if (running.has(id)) continue;
          // Once accepted, the app waits for a result, not for another reply.
          if (accepted) broadcast({ type: "failed", commentId: id, reason: `Could not start the agent: ${err.message}` });
          else outcomes.delete(id);
        }
        reply({ type: "error", message: err.message });
      }
    });
  });

  // Dev: when the extension's files change, tell it to reload itself.
  if (watch) {
    const watcher = watchFolder(watch, (file) => {
      log(`extension changed (${file}), reloading Tweak`);
      for (const client of wss.clients) if (client.readyState === client.OPEN) client.send(JSON.stringify({ type: "reload" }));
    });
    wss.on("close", () => watcher.close());
  }

  return new Promise((resolve, reject) => {
    server.once("listening", () => resolve(wss));
    server.once("error", reject);
    server.listen(port, "127.0.0.1");
  });
}
