#!/usr/bin/env node
import { startServer, DEFAULT_PORT } from "./server.js";

const [command = "connect"] = process.argv.slice(2);

if (command !== "connect") {
  console.log("Usage: tweak connect   Start the bridge between the Tweak extension and Claude Code.");
  process.exit(command === "help" || command === "--help" ? 0 : 1);
}

const port = Number(process.env.TWEAK_PORT) || DEFAULT_PORT;
try {
  await startServer({ port });
  console.log(`Tweak bridge running on ws://127.0.0.1:${port}. Keep this terminal open.`);
} catch (err) {
  if (err.code === "EADDRINUSE") console.error(`Port ${port} is busy. Is another bridge already running?`);
  else console.error(err.message);
  process.exit(1);
}
