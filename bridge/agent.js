// Runs one batch of comments as one Claude Code task (the `claude` CLI in print mode)
// and reports progress and a per-comment result.
import { spawn } from "node:child_process";
import path from "node:path";

const RESULT_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["comments"],
  properties: {
    comments: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["id", "status", "summary"],
        properties: {
          id: { type: "string" },
          status: { type: "string", enum: ["done", "failed"] },
          summary: { type: "string" },
          files: { type: "array", items: { type: "string" } },
        },
      },
    },
  },
};

const MAX_HTML = 4000;

export function buildPrompt(comments) {
  const parts = [
    "You are working on the web app in the current folder. The user left comments on the running app in their browser.",
    "Handle every comment below. For an Edit comment, change the code so the page does what the comment asks. For an Ask comment, answer the question and do not change any files.",
    "Each comment comes with the page URL, a CSS selector and the HTML of the element it is pinned to. Use them to find the source that renders that element.",
    "Keep each change focused on its comment. Do not start or restart dev servers.",
    "When you are finished, report one result per comment id: status \"done\" or \"failed\", a one-sentence summary written to the user, and the files you changed.",
    "",
  ];
  for (const c of comments) {
    const html = (c.html || "").slice(0, MAX_HTML);
    parts.push(
      `<comment id="${c.id}" mode="${c.mode === "ask" ? "Ask" : "Edit"}">`,
      `Page: ${c.url}`,
      `Selector: ${c.selector}`,
      `Element HTML:\n${html}${(c.html || "").length > MAX_HTML ? "\n…(trimmed)" : ""}`,
      `Comment: ${c.text}`,
      "</comment>",
      "",
    );
  }
  return parts.join("\n");
}

function describeTool(block) {
  const input = block.input || {};
  const file = input.file_path || input.path || input.notebook_path;
  const name = file ? path.basename(file) : null;
  switch (block.name) {
    case "Edit":
    case "MultiEdit":
    case "Write":
      return name ? `Editing ${name}` : "Editing";
    case "Read":
      return name ? `Reading ${name}` : "Reading";
    case "Grep":
    case "Glob":
      return "Searching the code";
    default:
      return block.name;
  }
}

function parseResult(event) {
  if (event.structured_output && typeof event.structured_output === "object") return event.structured_output;
  const text = typeof event.result === "string" ? event.result : "";
  const match = text.match(/\{[\s\S]*\}/);
  if (!match) return null;
  try {
    return JSON.parse(match[0]);
  } catch {
    return null;
  }
}

/**
 * Runs a batch. Calls onEvent with {type: "progress"|"done"|"failed", ...}.
 * Returns {stop()}.
 */
export function runBatch({ folder, comments, onEvent, claudeBin = process.env.TWEAK_CLAUDE_BIN || "claude" }) {
  const ids = comments.map((c) => c.id);
  const editsAllowed = comments.some((c) => c.mode !== "ask");
  const tools = editsAllowed ? "Read Edit MultiEdit Write Glob Grep" : "Read Glob Grep";
  const args = [
    "-p",
    buildPrompt(comments),
    "--output-format",
    "stream-json",
    "--verbose",
    "--permission-mode",
    "acceptEdits",
    "--allowedTools",
    tools,
    "--json-schema",
    JSON.stringify(RESULT_SCHEMA),
  ];

  const started = Date.now();
  let steps = 0;
  let finished = false;
  let stderr = "";
  const child = spawn(claudeBin, args, { cwd: folder, stdio: ["ignore", "pipe", "pipe"] });

  const finish = (results, fallbackReason) => {
    if (finished) return;
    finished = true;
    const byId = new Map((results?.comments || []).map((r) => [r.id, r]));
    for (const id of ids) {
      const r = byId.get(id);
      if (r && r.status === "done") onEvent({ type: "done", commentId: id, summary: r.summary, files: r.files || [] });
      else onEvent({ type: "failed", commentId: id, reason: r?.summary || fallbackReason || "The agent did not report on this comment." });
    }
  };

  let buf = "";
  child.stdout.on("data", (chunk) => {
    buf += chunk;
    let nl;
    while ((nl = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      let event;
      try {
        event = JSON.parse(line);
      } catch {
        continue;
      }
      if (event.type === "assistant") {
        for (const block of event.message?.content || []) {
          // StructuredOutput is how the CLI returns the final report, not a step of the work.
          if (block.type !== "tool_use" || block.name === "StructuredOutput") continue;
          steps += 1;
          const text = describeTool(block);
          const elapsed = Math.round((Date.now() - started) / 1000);
          for (const id of ids) onEvent({ type: "progress", commentId: id, text, step: steps, elapsed });
        }
      } else if (event.type === "result") {
        if (event.is_error || event.subtype !== "success") finish(null, `The agent stopped: ${event.subtype || "error"}.`);
        else finish(parseResult(event), "The agent finished without a result for this comment.");
      }
    }
  });
  child.stderr.on("data", (d) => {
    stderr = (stderr + d).slice(-2000);
  });
  child.on("error", (err) => finish(null, `Could not start the agent: ${err.message}`));
  child.on("close", (code) => {
    const last = stderr.trim().split("\n").pop();
    finish(null, code === 0 ? undefined : `The agent exited (${code ?? "stopped"})${last ? `: ${last}` : ""}.`);
  });

  return {
    stop() {
      if (!finished) {
        finish(null, "Stopped.");
        child.kill("SIGTERM");
      }
    },
  };
}
