#!/usr/bin/env node
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { startServer, DEFAULT_PORT } from "./server.js";
import { ensurePlayground } from "./playground.js";

// Running from the repo: watch extension/ and reload the extension when it changes. TWEAK_WATCH=0 turns it off.
const extensionDir = fileURLToPath(new URL("../extension/", import.meta.url));
const watch = process.env.TWEAK_WATCH !== "0" && existsSync(extensionDir + "manifest.json") ? extensionDir : undefined;

const [command = "connect"] = process.argv.slice(2);

if (command !== "connect") {
  console.log("Usage: tweak connect   Start the bridge between the Tweak extension and Claude Code.");
  process.exit(command === "help" || command === "--help" ? 0 : 1);
}

const port = Number(process.env.TWEAK_PORT) || DEFAULT_PORT;

// Started by the Mac app: go away with it, so a newer Tweak never talks to an old bridge.
const parent = Number(process.env.TWEAK_PARENT_PID);
if (parent) {
  setInterval(() => {
    try {
      process.kill(parent, 0);
    } catch {
      process.exit(0);
    }
  }, 2000).unref();
}
try {
  await startServer({ port, watch });
  console.log(`Tweak bridge running on ws://127.0.0.1:${port}. Keep this terminal open.`);
  ensurePlayground()
    .then((dir) => console.log(`Practice app: http://127.0.0.1:${port}/playground/ (files in ${dir})`))
    .catch((err) => console.error(`Could not set up the practice app: ${err.message}`));
  if (watch) console.log("Watching extension/: Tweak reloads itself when its files change.");
} catch (err) {
  if (err.code === "EADDRINUSE") console.error(`Port ${port} is busy. Is another bridge already running?`);
  else console.error(err.message);
  process.exit(1);
}
