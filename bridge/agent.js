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
          answer: { type: "string" },
        },
      },
    },
  },
};

const MAX_HTML = 4000;

export function buildPrompt(comments, { hasCode = true } = {}) {
  const parts = [
    hasCode
      ? "You are working on the web app in the current folder. The user left comments on the running app in their browser."
      : "The user left questions on a web page they are looking at. You have no access to its source code: answer from the page URL and the element HTML below, and fetch the page if that helps.",
    "Handle every comment below. For an Edit comment, change the code so the page does what the comment asks. For an Ask comment, answer the question and do not change any files.",
    "Each comment comes with the page URL, a CSS selector and the HTML of the element it is pinned to. Use them to find what the user means.",
    "Some comments are on an area: the user drew a box over the page instead of clicking one element. Those list what was visible on top inside the box (elements hidden behind overlays or scrolled out of view are left out), the elements only partly inside it, and the text they could read there. The comment is about that part of the page as a whole, not about the element that happens to hold it.",
    "Keep each change focused on its comment. Do not start or restart dev servers.",
    "When you are finished, report one result per comment id: status \"done\" or \"failed\", a one-sentence summary written to the user, and the files you changed.",
    "For an Ask comment, also put the full answer in `answer`: Markdown, short, with a code snippet when it helps.",
    "",
  ];
  for (const c of comments) {
    const html = (c.html || "").slice(0, MAX_HTML);
    parts.push(`<comment id="${c.id}" mode="${c.mode === "ask" ? "Ask" : "Edit"}">`);
    if (c.source === "mac") parts.push(...describeMac(c));
    else parts.push(`Page: ${c.url}`);
    if (c.screenshot) parts.push(`Screenshot of what the user pointed at (read it to see): ${c.screenshot}`);
    if (c.source === "mac") {
      // described above
    } else if (c.area) parts.push(...describeArea(c));
    else parts.push(`Selector: ${c.selector}`, `Element HTML:\n${html}${(c.html || "").length > MAX_HTML ? "\n…(trimmed)" : ""}`);
    if (c.reference) {
      const ref = c.reference;
      parts.push(
        `Build this the way another site does it. Reference page: ${ref.url}`,
        `Reference element (${ref.selector}):\n${(ref.html || "").slice(0, MAX_HTML)}`,
        ref.question ? `The user asked about it: ${ref.question}` : "",
        ref.answer ? `What you found then:\n${ref.answer}` : "",
      );
    }
    for (const turn of c.thread || []) parts.push(`${turn.role === "agent" ? "Your earlier answer" : "User"}: ${turn.text}`);
    parts.push(`${c.thread?.length ? "Follow-up" : "Comment"}: ${c.text}`, "</comment>", "");
  }
  return parts.join("\n");
}

// A comment from the Tweak Mac app: what macOS accessibility reports instead of HTML.
export function describeMac(c) {
  const lines = [`Made with the Tweak Mac app in ${c.app || "an app"}${c.window ? `, window "${c.window}"` : ""}.`];
  if (c.url) lines.push(`Page: ${c.url}`);
  lines.push(
    c.area ? "The user drew a box on the screen. What macOS accessibility reports inside it:" : "The element, as macOS accessibility reports it (role, label, value, DOM id and classes when it's a web page; not HTML):",
    (c.html || "").slice(0, MAX_HTML * 2),
  );
  if (c.selector) lines.push(`Selector guess: ${c.selector}`);
  return lines;
}

// An area comment: a box the user drew, described by what they could see inside it.
export function describeArea(c) {
  const a = c.area;
  const v = a.viewport || {};
  const lines = [
    `Area: a ${Math.round(a.width)}×${Math.round(a.height)} px box at (${v.x}, ${v.y}) in a ${v.width}×${v.height} px browser window.`,
    `Smallest element holding the box: ${c.selector}`,
  ];
  let budget = MAX_HTML * 2;
  if (a.items?.length) {
    lines.push(`Visible elements inside the box${a.truncated ? " (the first " + a.items.length + ")" : ""}:`);
    for (const item of a.items) {
      const html = (item.html || "").slice(0, Math.max(200, budget));
      budget -= html.length;
      lines.push(`- ${item.selector}\n${html}`);
    }
  } else lines.push("No element lies mostly inside the box: it marks a region of the elements below.");
  if (a.partly?.length) lines.push(`Partly inside the box: ${a.partly.map((p) => `${p.selector} (${p.share}% of the box)`).join("; ")}`);
  if (a.text) lines.push(`Text visible in the box: "${a.text}"`);
  return lines;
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
    case "WebFetch":
      return "Reading the page";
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

export function toolsFor({ hasCode, editsAllowed, images = false }) {
  if (!hasCode) return images ? "WebFetch,Read" : "WebFetch"; // no project: the web page (and the screenshots), never the code
  if (!editsAllowed) return "Read,Glob,Grep"; // Ask on your own app: read the code only
  return "Read,Edit,Write,Glob,Grep";
}

/**
 * Runs a batch. Calls onEvent with {type: "progress"|"done"|"failed", ...}.
 * Returns {stop()}.
 */
export function runBatch({ folder, comments, onEvent, hasCode = true, claudeBin = process.env.TWEAK_CLAUDE_BIN || "claude" }) {
  const ids = comments.map((c) => c.id);
  const editsAllowed = hasCode && comments.some((c) => c.mode !== "ask");
  // --tools limits which tools exist at all; --allowedTools only skips the permission prompt for them.
  const shotDirs = [...new Set(comments.filter((c) => c.screenshot).map((c) => path.dirname(c.screenshot)))];
  const tools = toolsFor({ hasCode, editsAllowed, images: shotDirs.length > 0 });
  const args = [
    "-p",
    buildPrompt(comments, { hasCode }),
    "--output-format",
    "stream-json",
    "--verbose",
    "--permission-mode",
    "acceptEdits",
    "--tools",
    tools,
    "--allowedTools",
    tools,
    "--strict-mcp-config",
    "--json-schema",
    JSON.stringify(RESULT_SCHEMA),
    ...shotDirs.flatMap((d) => ["--add-dir", d]),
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
      if (r && r.status === "done") onEvent({ type: "done", commentId: id, summary: r.summary, answer: r.answer, files: r.files || [] });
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

// ---- Retouch ------------------------------------------------------------------
// Temporary page changes: the agent gets no tools and returns DOM operations,
// which the extension applies to the open tab only.

const RETOUCH_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["ops", "summary"],
  properties: {
    summary: { type: "string" },
    ops: {
      type: "array",
      items: {
        type: "object",
        additionalProperties: false,
        required: ["action", "selector"],
        properties: {
          selector: { type: "string" },
          action: { type: "string", enum: ["setText", "setHTML", "setAttribute", "setStyle", "hide", "remove", "insertHTML"] },
          name: { type: "string" },
          value: { type: "string" },
          position: { type: "string", enum: ["beforebegin", "afterbegin", "beforeend", "afterend"] },
        },
      },
    },
  },
};

const MAX_RETOUCH_HTML = 30000;

export function buildRetouchPrompt({ url, html, instruction }) {
  const trimmed = (html || "").length > MAX_RETOUCH_HTML;
  return [
    "The user wants to change how part of a web page looks in their browser tab, for example before taking a screenshot. The change is temporary and only in their tab; no code is changed.",
    "Return DOM operations that make the change. Each operation has a CSS `selector` relative to the target element below (use \":scope\" for the target itself) and an `action`:",
    "- setText: replace the element's text with `value`",
    "- setHTML: replace the element's contents with the HTML in `value`",
    "- setAttribute: set attribute `name` to `value`",
    "- setStyle: set CSS property `name` (kebab-case) to `value`",
    "- hide: hide the element",
    "- remove: remove the element",
    "- insertHTML: insert the HTML in `value` at `position` (beforebegin, afterbegin, beforeend, afterend)",
    "Prefer setText and setStyle. Keep the page's existing structure and classes so it still looks native. Never add scripts or event handlers.",
    "Also return a one-sentence `summary` of what you changed, written to the user.",
    "",
    `Page: ${url}`,
    `Target element HTML${trimmed ? " (trimmed)" : ""}:`,
    (html || "").slice(0, MAX_RETOUCH_HTML),
    "",
    `Change: ${instruction}`,
  ].join("\n");
}

export function runRetouch({ folder, request, onDone, claudeBin = process.env.TWEAK_CLAUDE_BIN || "claude" }) {
  const args = [
    "-p",
    buildRetouchPrompt(request),
    "--output-format",
    "json",
    "--tools",
    "",
    "--strict-mcp-config",
    "--json-schema",
    JSON.stringify(RETOUCH_SCHEMA),
  ];
  const child = spawn(claudeBin, args, { cwd: folder, stdio: ["ignore", "pipe", "pipe"] });
  let out = "";
  let err = "";
  let finished = false;
  const finish = (res) => {
    if (!finished) {
      finished = true;
      onDone(res);
    }
  };
  child.stdout.on("data", (d) => (out += d));
  child.stderr.on("data", (d) => (err = (err + d).slice(-2000)));
  child.on("error", (e) => finish({ ok: false, reason: `Could not start the agent: ${e.message}` }));
  child.on("close", (code) => {
    let event = null;
    try {
      event = JSON.parse(out.trim().split("\n").pop());
    } catch {}
    const result = event && !event.is_error ? parseResult(event) : null;
    if (result && Array.isArray(result.ops)) return finish({ ok: true, ops: result.ops, summary: result.summary || "" });
    const last = err.trim().split("\n").pop();
    finish({ ok: false, reason: `The agent didn't return changes${code ? ` (exit ${code})` : ""}${last ? `: ${last}` : ""}.` });
  });
  return { stop: () => child.kill("SIGTERM") };
}
