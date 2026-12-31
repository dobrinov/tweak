#!/usr/bin/env node
// Test double for the `claude` CLI: prints a short stream-json run that edits one file
// and reports every comment id found in the prompt as done.
const prompt = process.argv[process.argv.indexOf("-p") + 1] || "";
const found = [...prompt.matchAll(/<comment id="([^"]+)" mode="(\w+)">/g)].map((m) => ({ id: m[1], mode: m[2] }));
const line = (o) => process.stdout.write(JSON.stringify(o) + "\n");

if (prompt.includes("temporary and only in their tab")) {
  // Retouch: one JSON result, no tools.
  const tools = process.argv[process.argv.indexOf("--tools") + 1];
  line({
    type: "result",
    subtype: "success",
    is_error: false,
    structured_output: { summary: `Greeted Maya (tools: "${tools}").`, ops: [{ selector: "h1", action: "setText", value: "Good morning, Maya" }] },
  });
  process.exit(0);
}

if (prompt.includes("Turn the recording into the screens")) {
  // Record a demo: write the screens the way Claude would, from the test fixture.
  const fs = await import("node:fs");
  const fixture = new URL("./demo/fixture.html", import.meta.url);
  line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Read", input: { file_path: `${process.cwd()}/step-01.png` } }] } });
  line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Write", input: { file_path: `${process.cwd()}/screens.html` } }] } });
  if (!process.env.FAKE_CLAUDE_NO_SCREENS) fs.copyFileSync(fixture, `${process.cwd()}/screens.html`);
  line({ type: "result", subtype: "success", is_error: false, structured_output: { title: "Chasing an overdue invoice", summary: "Six steps across the web app and the phone." } });
  process.exit(0);
}

if (prompt.includes("You are giving a demo of the user's app")) {
  // Let Claude do it: call the tools over MCP the way the CLI does.
  const { url } = JSON.parse(process.argv[process.argv.indexOf("--mcp-config") + 1]).mcpServers.tweak;
  let id = 0;
  const rpc = async (method, params) =>
    (await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }) })).json();
  const call = async (name, input) => {
    line({ type: "assistant", message: { content: [{ type: "tool_use", name: `mcp__tweak__${name}`, input }] } });
    return (await rpc("tools/call", { name, arguments: input })).result;
  };
  await rpc("initialize", { protocolVersion: "2025-06-18" });
  await call("look", {});
  const away = await call("open_url", { url: "https://elsewhere.example/?q=1" });
  const clicked = await call("click", { element: 1, caption: "Open the invoice" });
  if (process.env.FAKE_CLAUDE_HANG) await new Promise((r) => setTimeout(r, 60_000));
  line({ type: "result", subtype: "success", is_error: false, structured_output: { finished: true, title: "Invoices", summary: `${away.isError} · ${clicked.content.map((c) => c.type)}` } });
  process.exit(0);
}

const tools = process.argv[process.argv.indexOf("--tools") + 1];
line({ type: "system", subtype: "init", cwd: process.cwd(), tools });
line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Read", input: { file_path: `${process.cwd()}/index.html` } }] } });
line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Edit", input: { file_path: `${process.cwd()}/index.html` } }] } });
if (process.env.FAKE_CLAUDE_FAIL) {
  line({ type: "result", subtype: "error_during_execution", is_error: true });
} else {
  line({
    type: "result",
    subtype: "success",
    is_error: false,
    structured_output: {
      comments: found.map(({ id, mode }) =>
        mode === "Ask"
          ? { id, status: "done", summary: `Answered ${id}.`, answer: `Answer for ${id} from ${process.cwd()}`, files: [] }
          : { id, status: "done", summary: `Handled ${id}.`, files: ["index.html"] },
      ),
    },
  });
}
