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
import { saveScreenshot, reveal } from "./files.js";
import { watchFolder } from "./watch.js";

export const DEFAULT_PORT = 47321;
const HELPER = fileURLToPath(new URL("./helper.js", import.meta.url));
const INSPECT_TIMEOUT = 700;
const STARTED = Date.now();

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
const VERSION = "0.7.0";
// Ask comments on sites without a project run here: an empty folder, so the agent has no code to read.
const ASK_FOLDER = path.join(os.tmpdir(), "tweak-ask");

export function startServer({ port = DEFAULT_PORT, log = console.log, run = runBatch, retouch = runRetouch, demo = runDemo, watch, playground = PLAYGROUND_DIR } = {}) {
  // Plain HTTP on the same port serves the practice app at /playground/ (GET only, nothing else).
  const server = http.createServer((req, res) => {
    if (req.method === "GET" && new URL(req.url, "http://localhost").pathname === "/tweak.js") {
      res.writeHead(200, { "Content-Type": "text/javascript; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" });
      return res.end(readFileSync(HELPER));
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

  // Asks the helpers on the page's port what's at a spot on the screen; the most
  // recently active page answers first, and the first one that finds something wins.
  const inspect = (msg) => {
    const port = localPort(msg.url);
    const candidates = [...helpers].filter(([, h]) => h.port === port).sort((a, b) => b[1].active - a[1].active);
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
      for (const [ws] of candidates) {
        const requestId = `i${++inspectId}`;
        ids.push(requestId);
        inspecting.set(requestId, (result) => {
          if (result.found) finish(result);
          else if (--left === 0) finish(result);
        });
        ws.send(JSON.stringify({ type: "inspect", requestId, rect: msg.rect, area: Boolean(msg.area) }));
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
      for (const client of wss.clients) if (client.readyState === client.OPEN) client.send(JSON.stringify(msg));
    };
    // pid, folder and start time let the Mac app spot a bridge left over from an older build of itself.
    send({ type: "hello", version: VERSION, agent: "Claude Code", pid: process.pid, dir: path.dirname(HELPER), started: STARTED });
    const ping = setInterval(() => send({ type: "ping" }), 20000);
    ws.on("close", () => clearInterval(ping));

    ws.on("message", async (raw) => {
      let msg;
      try {
        msg = JSON.parse(raw);
      } catch {
        return;
      }
      const reply = (body) => send({ ...body, replyTo: msg.id });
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
          case "pong":
            break;
          default:
            reply({ type: "error", message: `Unknown message type: ${msg.type}` });
        }
      } catch (err) {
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
