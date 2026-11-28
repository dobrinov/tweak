// Saves screenshots to the Desktop and shows them in the file manager.
import { writeFile, stat } from "node:fs/promises";
import { execFile } from "node:child_process";
import os from "node:os";
import path from "node:path";

const saved = new Set(); // only files we wrote may be revealed

export async function saveDir() {
  if (process.env.TWEAK_SAVE_DIR) return process.env.TWEAK_SAVE_DIR;
  const desktop = path.join(os.homedir(), "Desktop");
  try {
    if ((await stat(desktop)).isDirectory()) return desktop;
  } catch {}
  return os.homedir();
}

// Keeps names to safe characters and never lets a name leave the save folder.
export function safeName(name) {
  const base = path.basename(String(name || "screenshot")).replace(/\.png$/i, "");
  const clean = base.replace(/[^\w.-]+/g, "-").replace(/^[-.]+|[-.]+$/g, "").slice(0, 80) || "screenshot";
  return `${clean}.png`;
}

async function exists(p) {
  try {
    await stat(p);
    return true;
  } catch {
    return false;
  }
}

export async function saveScreenshot({ name, data }) {
  const match = /^data:image\/png;base64,(.+)$/.exec(data || "");
  if (!match) throw new Error("Expected a PNG data URL.");
  const dir = await saveDir();
  const file = safeName(name);
  let target = path.join(dir, file);
  for (let i = 2; await exists(target); i++) target = path.join(dir, file.replace(/\.png$/, `-${i}.png`));
  await writeFile(target, Buffer.from(match[1], "base64"));
  saved.add(target);
  return { path: target, folder: path.basename(dir) };
}

export function reveal(file) {
  if (!saved.has(file)) throw new Error("Can only show screenshots Tweak saved.");
  const [cmd, args] =
    process.platform === "darwin"
      ? ["open", ["-R", file]]
      : process.platform === "win32"
        ? ["explorer", [`/select,${file}`]]
        : ["xdg-open", [path.dirname(file)]];
  execFile(cmd, args, () => {});
}
