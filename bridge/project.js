// Finds the code folder behind a localhost URL:
// port -> listening process -> its working directory -> git worktree and branch.
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { existsSync } from "node:fs";
import path from "node:path";

const run = promisify(execFile);

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]", "0.0.0.0"]);

export function localPort(pageUrl) {
  let u;
  try {
    u = new URL(pageUrl);
  } catch {
    return null;
  }
  if (!LOCAL_HOSTS.has(u.hostname)) return null;
  if (u.port) return Number(u.port);
  return u.protocol === "https:" ? 443 : 80;
}

async function out(cmd, args) {
  try {
    const { stdout } = await run(cmd, args, { timeout: 5000 });
    return stdout.trim();
  } catch {
    return "";
  }
}

// Two servers can share a port: one on 127.0.0.1 and one on every address. The system
// hands a connection to the one that names the address, so that is whose page it is.
export function listenerFor(host, listeners) {
  const loopback = { "127.0.0.1": ["127.0.0.1"], "[::1]": ["[::1]"], "0.0.0.0": ["127.0.0.1"] }[host] || ["127.0.0.1", "[::1]"];
  const named = listeners.find((l) => loopback.includes(l.address));
  return (named || listeners.find((l) => l.address === "*") || listeners[0])?.pid ?? null;
}

async function pidForPort(port, host) {
  // -Fpn prints a line per field: p<pid>, then n<address>:<port> for each socket.
  const listeners = [];
  let pid = null;
  for (const line of (await out("lsof", ["-nP", `-iTCP:${port}`, "-sTCP:LISTEN", "-Fpn"])).split("\n")) {
    if (line.startsWith("p")) pid = Number(line.slice(1));
    else if (line.startsWith("n") && pid) listeners.push({ pid, address: line.slice(1, line.lastIndexOf(":")) });
  }
  return listenerFor(host, listeners);
}

async function cwdForPid(pid) {
  // -Fn prints fields; the cwd line starts with "n".
  const lines = await out("lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]);
  const line = lines.split("\n").find((l) => l.startsWith("n"));
  return line ? line.slice(1) : null;
}

export async function gitInfo(folder) {
  const root = await out("git", ["-C", folder, "rev-parse", "--show-toplevel"]);
  if (!root) return { root: folder, branch: null };
  const branch = await out("git", ["-C", folder, "rev-parse", "--abbrev-ref", "HEAD"]);
  // A linked worktree has its own git dir inside the main repo's common one.
  const [gitDir, commonDir] = (await out("git", ["-C", folder, "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"])).split("\n");
  const worktree = Boolean(gitDir && commonDir && gitDir !== commonDir);
  return { root, branch: branch || null, worktree };
}

/**
 * @returns {Promise<null | {name: string, folder: string, branch: string|null, port: number}>}
 */
export async function resolveProject(pageUrl) {
  const port = localPort(pageUrl);
  if (!port) return null;
  const pid = await pidForPort(port, new URL(pageUrl).hostname);
  if (!pid) return null;
  const cwd = await cwdForPid(pid);
  if (!cwd || !existsSync(cwd)) return null; // the folder can be gone while its server still runs
  const { root, branch, worktree } = await gitInfo(cwd);
  return { name: path.basename(root), folder: root, servedFrom: cwd, branch, worktree, port };
}

// A folder the user picked (the Mac app, for apps that aren't web pages on localhost).
export async function projectForFolder(folder) {
  if (!folder || !path.isAbsolute(folder)) return null;
  const { root, branch, worktree } = await gitInfo(folder);
  return { name: path.basename(root), folder: root, servedFrom: folder, branch, worktree, port: null };
}
