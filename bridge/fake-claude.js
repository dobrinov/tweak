#!/usr/bin/env node
// Test double for the `claude` CLI: prints a short stream-json run that edits one file
// and reports every comment id found in the prompt as done.
const prompt = process.argv[process.argv.indexOf("-p") + 1] || "";
const ids = [...prompt.matchAll(/<comment id="([^"]+)"/g)].map((m) => m[1]);
const line = (o) => process.stdout.write(JSON.stringify(o) + "\n");

line({ type: "system", subtype: "init", cwd: process.cwd() });
line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Read", input: { file_path: `${process.cwd()}/index.html` } }] } });
line({ type: "assistant", message: { content: [{ type: "tool_use", name: "Edit", input: { file_path: `${process.cwd()}/index.html` } }] } });
if (process.env.FAKE_CLAUDE_FAIL) {
  line({ type: "result", subtype: "error_during_execution", is_error: true });
} else {
  line({
    type: "result",
    subtype: "success",
    is_error: false,
    structured_output: { comments: ids.map((id) => ({ id, status: "done", summary: `Handled ${id}.`, files: ["index.html"] })) },
  });
}
