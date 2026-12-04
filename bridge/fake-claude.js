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
