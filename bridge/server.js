// WebSocket server the extension connects to. Binds to loopback only and refuses
// connections from web pages (only chrome-extension:// origins, or local tools with no Origin).
import { WebSocketServer } from "ws";
import http from "node:http";
import { mkdirSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { resolveProject, localPort, projectForFolder } from "./project.js";
import { PLAYGROUND_DIR, ensurePlayground, resetPlayground, servePlayground } from "./playground.js";
import { runBatch, runRetouch } from "./agent.js";
import { saveScreenshot, reveal } from "./files.js";
import { watchFolder } from "./watch.js";

export const DEFAULT_PORT = 47321;
const VERSION = "0.7.0";
// Ask comments on sites without a project run here: an empty folder, so the agent has no code to read.
const ASK_FOLDER = path.join(os.tmpdir(), "tweak-ask");

export function startServer({ port = DEFAULT_PORT, log = console.log, run = runBatch, retouch = runRetouch, watch, playground = PLAYGROUND_DIR } = {}) {
  // Plain HTTP on the same port serves the practice app at /playground/ (GET only, nothing else).
  const server = http.createServer((req, res) => {
    servePlayground(req, res, playground).catch(() => res.writeHead(500).end());
  });
  const wss = new WebSocketServer({
    server,
    verifyClient: ({ origin }) => !origin || origin.startsWith("chrome-extension://"),
  });
  wss.on("close", () => server.close());
  const running = new Map(); // commentId -> {stop, folder}

  // A page served by this bridge is the playground; anything else is looked up by its port.
  const projectFor = async (url) => {
    if (localPort(url) !== server.address()?.port) return resolveProject(url);
    await ensurePlayground(playground);
    return { name: "tweak-playground", folder: playground, servedFrom: playground, branch: "main", port: server.address().port, playground: true };
  };

  wss.on("connection", (ws) => {
    const send = (msg) => ws.readyState === ws.OPEN && ws.send(JSON.stringify(msg));
    const broadcast = (msg) => {
      for (const client of wss.clients) if (client.readyState === client.OPEN) client.send(JSON.stringify(msg));
    };
    send({ type: "hello", version: VERSION, agent: "Claude Code" });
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
