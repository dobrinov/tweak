// "Record a demo": the Mac app records clicks, typing, tab and app switches while the
// user goes through their app, with a screenshot of each step. Claude turns that into
// the screens and the flow of a prototype (screens.html), and Tweak puts them in a
// fixed player (demo/player.html): playback, explore mode, tabs, phone and hand-offs.
import { spawn } from "node:child_process";
import { readFileSync, existsSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";
import { describeTool, parseResult } from "./agent.js";
import { fetchAssets, inlineAssets, pngSize } from "./assets.js";

const PLAYER = fileURLToPath(new URL("./demo/player.html", import.meta.url));
const MARK = "<!--TWEAK:SCREENS-->";

// Demos live in the Mac app's support folder; the bridge works on nothing else.
export const DEMOS_DIR = process.env.TWEAK_DEMOS_DIR || path.join(os.homedir(), "Library", "Application Support", "Tweak", "demos");

export function isDemoFolder(folder) {
  if (typeof folder !== "string" || !folder) return false;
  const rel = path.relative(DEMOS_DIR, path.resolve(folder));
  return Boolean(rel) && !rel.startsWith("..") && !path.isAbsolute(rel) && !rel.includes(path.sep);
}

const RESULT_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["title", "summary"],
  properties: {
    title: { type: "string" },
    summary: { type: "string" },
  },
};

const fmtRect = (r) => (r ? `${Math.round(r.w)}×${Math.round(r.h)} at (${Math.round(r.x)}, ${Math.round(r.y)})` : "");

// One step of the recording as text for the prompt.
export function describeStep(s) {
  const where = [
    s.app,
    s.device === "mobile" ? `phone${s.platform ? ` (${s.platform})` : ""}` : s.device,
    s.window ? `window "${s.window}"` : "",
    s.url ? `page ${s.url}` : "",
  ]
    .filter(Boolean)
    .join(", ");
  const head = `Step ${s.n} · ${Number(s.t || 0).toFixed(1)} s · ${where}`;
  const lines = [head];
  switch (s.kind) {
    case "click":
      if (s.device === "web" && s.point && s.point.y < 0) {
        lines.push(`Clicked ${s.element?.label || "something"} in the browser's tabs or toolbar, above the page (a tab switch or the address bar).`);
        break;
      }
      lines.push(
        `Clicked ${s.element?.label || "something"}${s.point ? ` at (${Math.round(s.point.x)}, ${Math.round(s.point.y)}) in the recorded area` : ""}${s.element?.frame ? `; the element is ${fmtRect(s.element.frame)}` : ""}.`,
      );
      break;
    case "type":
      lines.push(`Typed ${s.secure ? "a password (show it as dots)" : `“${s.text}”`} into ${s.element?.label || "the focused field"}.`);
      break;
    case "key":
      lines.push(`Pressed ${s.key}${s.element?.label ? ` in ${s.element.label}` : ""}.`);
      break;
    case "switchApp":
      lines.push(`Switched to ${s.app}${s.device === "mobile" ? " (the phone)" : ""}.`);
      break;
    case "navigate":
      lines.push(
        `The ${s.device === "web" ? "page" : "window"} changed without a click (another tab, the address bar, or a redirect)${s.from ? `: from ${s.from}` : ""}.`,
      );
      break;
    case "start":
      lines.push("Where the demo starts: how it looked when the user began.");
      break;
    case "end":
      lines.push("End of the recording: how it looked at the end.");
      break;
    default:
      lines.push(s.kind || "Step");
  }
  if (s.viewport)
    lines.push(
      `Recorded area: ${Math.round(s.viewport.w)}×${Math.round(s.viewport.h)} points (${s.device === "web" ? "the browser's page area, without its toolbar" : "the app's window"}); the screenshot shows exactly this.`,
    );
  else if (s.windowSize) lines.push(`Window: ${Math.round(s.windowSize.w)}×${Math.round(s.windowSize.h)} points.`);
  if (s.caption) lines.push(`Caption suggested while doing it: ${s.caption}`);
  if (s.element?.describe) lines.push(`Element (macOS accessibility):\n${String(s.element.describe).slice(0, 1200)}`);
  if (s.dom) lines.push(`From the page (Tweak's dev helper):\n${String(s.dom).slice(0, 2500)}`);
  if (s.screenshot) lines.push(`Screenshot at this moment: ${s.screenshot}${s.shot ? ` (${s.shot.width}×${s.shot.height} px)` : ""}`);
  return lines.join("\n");
}

export function buildDemoPrompt({ recording, folder, project, assets = [] }) {
  const steps = (recording.steps || []).map((s) => (s.screenshot && !s.shot ? { ...s, shot: pngSize(path.join(folder, s.screenshot)) } : s));
  const devices = [...new Set(steps.map((s) => s.device).filter(Boolean))];
  return [
    "The user recorded a demo of their app: they clicked through it while Tweak watched. Turn the recording into the screens and the flow of a clickable prototype that replays what they did.",
    `The recording is in ${folder}: steps.json, and one screenshot per step (step-NN.png). Read the screenshots: each shows the screen at the moment of that step, so the next step's screenshot shows the result. The screenshots are your main source for how things look.`,
    project
      ? `The app's source code is in ${project} (read only: never change, create or delete anything there). Use it for exact copy, colors, spacing, fonts and icons.`
      : "You don't have the app's source code: work from the screenshots and the element details.",
    recording.title ? `The user calls this demo: ${recording.title}` : "",
    recording.instruction
      ? `Claude did this demo for the user, from this instruction:\n<instruction>\n${recording.instruction}\n</instruction>\nIt was finding its way around, so expect detours and second tries: keep only the path that shows what the instruction asks for. Start from the captions it suggested.`
      : "",
    recording.notes ? `Notes from the user: ${recording.notes}` : "",
    `Devices in the recording: ${devices.join(", ") || "web"}.`,
    "",
    `Write one file: ${path.join(folder, "screens.html")}. Tweak puts it inside its demo player, which draws the browser window (tabs, address bar), the phone, the cursor, captions, playback controls and an explore mode. The file is a fragment with exactly these parts and nothing else:`,
    '1. One <style> element with all the CSS. It applies inside every screen. The player wraps each screen\'s content in <div class="tw-root" data-screen="ID">, so per-screen rules can start with [data-screen="ID"]. Don\'t style html or body; style .tw-root instead.',
    '2. One <template> per screen: <template data-screen="ID" data-device="web|mobile|desktop" data-title="…" data-width="…" data-height="…"> with the screen\'s HTML inside. For web screens also data-url (the page URL as shown in the address bar) and data-tab (the title in its browser tab; screens in the same tab share it). For mobile screens data-status="light" when the top of the screen is dark. For desktop screens data-app (the app\'s name).',
    "   data-width / data-height: the content area in CSS pixels. Web: the browser's page area without its toolbar, tabs and address bar (the player draws those). Mobile: the device screen in points, e.g. 390×844; leave the top 54 px for the status bar and the bottom 34 px for the home indicator, which the player draws on top. Desktop: the window without its title bar.",
    '3. One <script type="application/json" id="tweak-flow"> with {"title": "…", "summary": "one sentence on what the demo shows", "steps": [ … ]}. Each step: {"screen": ID it happens on, "action": "click"|"type"|"key"|"tab"|"handoff"|"navigate", "target": CSS selector in that screen, "value": text typed or key pressed, "go": ID of the screen it leads to, "caption": "…", "detail": optional second line}.',
    "",
    "How to build it:",
    "- A screen is each distinct state the user saw. Reuse a screen when they come back to it. A menu opening, a modal or a filled-in form can be its own screen when it matters to the story.",
    "- Rebuild each screen in HTML and CSS so it looks like the screenshot: same layout, real copy, colors, type sizes, spacing. Content can scroll when it's taller than the screen. No scripts, no event handlers, and nothing loaded from the web.",
    "- Use the app's real assets everywhere, never a lookalike: the demo must not differ from the app. Logos, icons, illustrations, avatars, photos and fonts all come from the app itself:",
    '  - From the source code: copy SVG markup exactly as the app has it (icon components, inline SVGs, sprite symbols, icon packages in node_modules). Reference any image or font file with asset: and its absolute path, e.g. <img src="asset:/path/to/app/public/logo.svg">, or in CSS url(asset:/path/to/font.woff2). Use the app\'s own font files with @font-face and its real font-family names.',
    "  - Files the app's pages loaded (downloaded for you, listed below): reference them as asset:assets/<file>.",
    "  - Anything that only exists in a screenshot (a photo, an avatar, a logo you can't find in the code): cut it out of the screenshot with asset:crop:step-NN.png:x,y,w,h, in that screenshot's pixels, and size it in CSS to its size on the screen.",
    "  - Tweak replaces every asset: reference with the file itself, so the prototype stays one file. Never redraw a logo or an icon from memory, never use emoji or unicode symbols instead of the app's icons, and don't fall back to a generic font when the app ships its own.",
    '- Mark each step\'s target with data-hit="a-name" and use [data-hit="a-name"] as the step\'s target. Every target must match exactly one element on its screen.',
    '- Make it explorable: every element that leads to another screen you built gets data-go="ID": the recorded targets and also other obvious navigation (menu items, tabs, back links, buttons) when you built where they go. data-go="back" goes back. Never point data-go at a screen that doesn\'t exist. Inputs, checkboxes and selects stay real form controls so people can play with them.',
    '- Steps: click (with go when the screen changes), type (target an input or textarea; value is the text), key (value like "Enter" or "⌘K"; go if it changed the screen), tab (the user switched browser tab: target is optional, go is the screen in that tab), handoff (the user moved from the browser to the phone or back: no target, go is the screen on the other device), navigate (the page changed another way: go).',
    "- Cut what doesn't help the demo. People make mistakes while recording: a wrong click they then undo, a menu opened and closed again, going back to try again, a typo they deleted, a page they opened by accident, scrolling around looking for something. Leave those out and keep only the path that shows the feature, as if it had been done right the first time. Merge repeated clicks and typing into one step, drop clicks that changed nothing unless they matter, and leave out anything unrelated to the app being shown.",
    "- Waiting isn't part of the story: pauses, spinners, loading screens and half-loaded pages (long gaps between step times are usually this). Don't build screens for them; go straight to the loaded state. The player sets its own pace.",
    '- Captions: one short sentence each, saying what happens and why it matters to someone watching, e.g. "Open the overdue invoice" or "Pay it from the phone". No step numbers.',
    "- When you're done, read screens.html once more and check: every step's screen exists, every target matches one element, every go and data-go names a screen that exists, and the JSON parses.",
    "",
    "Finally report a short title for the demo and a one-sentence summary written to the user.",
    "",
    ...(assets.length
      ? [
          `Assets the app's pages loaded, downloaded to ${path.join(folder, "assets")} (Read the images to see which is which):`,
          ...assets.slice(0, 80).map((a) => `- asset:${a.file} ← ${a.url} (${a.kind}${a.width ? `, ${a.width}×${a.height} px` : ""}, ${a.type})`),
          "",
        ]
      : []),
    "The recording:",
    "",
    ...steps.map(describeStep).flatMap((s) => [s, ""]),
  ]
    .filter((l, i, a) => l !== "" || a[i - 1] !== "")
    .join("\n");
}

/** Checks Claude's fragment. Returns {ok, reason, screens, steps}. */
export function checkScreens(fragment) {
  const ids = [...fragment.matchAll(/<template\b[^>]*\bdata-screen="([^"]+)"/g)].map((m) => m[1]);
  if (!ids.length) return { ok: false, reason: "The prototype has no screens." };
  const m = fragment.match(/<script[^>]*id="tweak-flow"[^>]*>([\s\S]*?)<\/script>/);
  if (!m) return { ok: false, reason: "The prototype has no flow." };
  let flow;
  try {
    flow = JSON.parse(m[1]);
  } catch (e) {
    return { ok: false, reason: `The prototype's flow isn't valid JSON: ${e.message}` };
  }
  const steps = Array.isArray(flow.steps) ? flow.steps : [];
  const missing = steps.filter((s) => !ids.includes(s.screen)).map((s) => s.screen);
  return { ok: true, screens: ids.length, steps: steps.length, title: flow.title, missing };
}

/** The standalone prototype: the player with the screens inside. */
export function assemble(fragment, { title } = {}) {
  const player = readFileSync(PLAYER, "utf8");
  // The fragment goes in verbatim, inside an inert <template>; only the marker is taken out.
  const safe = fragment.replace(/<!--TWEAK:SCREENS-->/g, "");
  const name = String(title || "Demo").replace(/[<&]/g, "");
  return player.replace("<title>Demo</title>", `<title>${name}</title>`).replace(MARK, () => safe);
}

/**
 * Builds the prototype for a recorded demo. Calls onEvent with progress, done or failed
 * events (commentId is the demo's id, so the apps treat it like any other run).
 */
export function runDemo({ id, folder, project, onEvent, claudeBin = process.env.TWEAK_CLAUDE_BIN || "claude" }) {
  let recording;
  try {
    recording = JSON.parse(readFileSync(path.join(folder, "steps.json"), "utf8"));
  } catch (e) {
    onEvent({ type: "failed", commentId: id, reason: `Couldn't read the recording: ${e.message}` });
    return { stop() {} };
  }
  let child = null;
  let finished = false;
  let stderr = "";
  const started = Date.now();
  let steps = 0;
  const tools = "Read,Write,Edit,Glob,Grep";

  const finish = (result, reason) => {
    if (finished) return;
    finished = true;
    if (!result) return onEvent({ type: "failed", commentId: id, reason: reason || "The agent stopped." });
    const file = path.join(folder, "screens.html");
    if (!existsSync(file)) return onEvent({ type: "failed", commentId: id, reason: "The agent finished without writing the prototype." });
    const fragment = readFileSync(file, "utf8");
    const check = checkScreens(fragment);
    if (!check.ok) return onEvent({ type: "failed", commentId: id, reason: check.reason });
    const title = result.title || check.title || recording.title || "Demo";
    const { html, inlined, missing } = inlineAssets(fragment, { folder, project });
    const out = path.join(folder, "prototype.html");
    writeFileSync(out, assemble(html, { title }));
    onEvent({
      type: "done",
      commentId: id,
      summary:
        (result.summary || `${check.screens} screens, ${check.steps} steps.`) +
        (missing.length ? ` (${missing.length} asset${missing.length > 1 ? "s" : ""} couldn't be found.)` : ""),
      title,
      files: [out],
      prototype: out,
      screens: check.screens,
      steps: check.steps,
      assets: inlined,
      missingAssets: missing,
    });
  };

  const launch = (assets) => {
    if (finished) return;
    const args = [
      "-p",
      buildDemoPrompt({ recording, folder, project, assets }),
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
      ...(project ? ["--add-dir", project] : []),
    ];
    child = spawn(claudeBin, args, { cwd: folder, stdio: ["ignore", "pipe", "pipe"] });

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
            if (block.type !== "tool_use" || block.name === "StructuredOutput") continue;
            steps += 1;
            let text = describeTool(block);
            const file = block.input?.file_path || "";
            if (block.name === "Read" && /step-\d+\.png$/.test(file)) text = `Looking at ${path.basename(file, ".png").replace("step-", "step ")}`;
            else if (/screens\.html$/.test(file) && block.name !== "Read") text = "Building the screens";
            onEvent({ type: "progress", commentId: id, text, step: steps, elapsed: Math.round((Date.now() - started) / 1000) });
          }
        } else if (event.type === "result") {
          if (event.is_error || event.subtype !== "success") finish(null, `The agent stopped: ${event.subtype || "error"}.`);
          else finish(parseResult(event) || {}, undefined);
        }
      }
    });
    child.stderr.on("data", (d) => (stderr = (stderr + d).slice(-2000)));
    child.on("error", (err) => finish(null, `Could not start the agent: ${err.message}`));
    child.on("close", (code) => {
      const last = stderr.trim().split("\n").pop();
      finish(null, code === 0 ? "The agent finished without a result." : `The agent exited (${code ?? "stopped"})${last ? `: ${last}` : ""}.`);
    });
  };

  // First the assets the app's local pages load, then Claude.
  const urls = (recording.steps || []).map((s) => s.url).filter(Boolean);
  onEvent({ type: "progress", commentId: id, text: "Collecting the app's assets", step: 0, elapsed: 0 });
  fetchAssets({ urls, folder })
    .catch(() => [])
    .then(launch);
  return {
    stop() {
      if (!finished) {
        finish(null, "Stopped.");
        child?.kill("SIGTERM");
      }
    },
  };
}
