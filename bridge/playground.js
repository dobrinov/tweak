// The practice app for the welcome page: a copy of bridge/playground/ in its own git repo,
// served by the bridge at http://127.0.0.1:<port>/playground/ so the real agent can edit it
// without touching any of the user's projects.
import { cp, mkdir, readFile, rm } from "node:fs/promises";
import { existsSync } from "node:fs";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const run = promisify(execFile);

export const TEMPLATE = fileURLToPath(new URL("./playground/", import.meta.url));
export const PLAYGROUND_DIR = process.env.TWEAK_PLAYGROUND || path.join(os.homedir(), ".tweak", "playground");
export const PLAYGROUND_PATH = "/playground/";

export async function ensurePlayground(dir = PLAYGROUND_DIR) {
  if (existsSync(path.join(dir, "index.html"))) return dir;
  await mkdir(dir, { recursive: true });
  await cp(TEMPLATE, dir, { recursive: true });
  const git = (...args) => run("git", ["-C", dir, ...args], { timeout: 10000 }).catch(() => null);
  await git("init", "-q", "-b", "main");
  await git("add", "-A");
  await git("-c", "user.name=Tweak", "-c", "user.email=tweak@localhost", "commit", "-q", "-m", "Fieldnotes playground");
  return dir;
}

// Puts the playground back to how it started.
export async function resetPlayground(dir = PLAYGROUND_DIR) {
  await rm(dir, { recursive: true, force: true });
  return ensurePlayground(dir);
}

const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".webp": "image/webp",
};

const notFound = (res) => res.writeHead(404, { "Content-Type": "text/plain" }).end("Not found");

// Serves GET /playground/* from the playground folder. Nothing else is served.
export async function servePlayground(req, res, dir = PLAYGROUND_DIR) {
  if (req.method !== "GET" && req.method !== "HEAD") return res.writeHead(405).end();
  let pathname;
  try {
    pathname = decodeURIComponent(new URL(req.url, "http://localhost").pathname);
  } catch {
    return notFound(res);
  }
  if (pathname === "/playground") return res.writeHead(302, { Location: PLAYGROUND_PATH }).end();
  if (!pathname.startsWith(PLAYGROUND_PATH)) return notFound(res);
  let rel = pathname.slice(PLAYGROUND_PATH.length) || "index.html";
  if (rel.endsWith("/")) rel += "index.html";
  // No dotfiles (keeps .git private) and nothing outside the folder.
  if (rel.split(/[\\/]/).some((part) => part.startsWith("."))) return notFound(res);
  const root = path.resolve(dir);
  const file = path.resolve(root, rel);
  if (!file.startsWith(root + path.sep)) return notFound(res);
  let body;
  try {
    await ensurePlayground(dir);
    body = await readFile(file);
  } catch {
    return notFound(res);
  }
  res.writeHead(200, {
    "Content-Type": TYPES[path.extname(file).toLowerCase()] || "application/octet-stream",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
  });
  res.end(req.method === "HEAD" ? undefined : body);
}
