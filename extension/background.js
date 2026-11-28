// Service worker: keeps the WebSocket to the local bridge, stores comments,
// and relays agent events to the tabs.
const BRIDGE_URL = "ws://127.0.0.1:47321";

let ws = null;
let connected = false;
let retryMs = 1000;
let nextId = 1;
const pending = new Map(); // request id -> {resolve, timer}

// ---- storage ---------------------------------------------------------------

async function loadComments() {
  const { comments = {} } = await chrome.storage.local.get("comments");
  return comments;
}
async function saveComments(comments) {
  await chrome.storage.local.set({ comments });
}
async function updateComment(id, patch) {
  const comments = await loadComments();
  if (!comments[id]) return null;
  comments[id] = { ...comments[id], ...patch, updatedAt: Date.now() };
  await saveComments(comments);
  notifyTabs({ type: "comment", comment: comments[id] });
  return comments[id];
}

export function pageKey(url) {
  try {
    const u = new URL(url);
    return u.origin + u.pathname + u.search;
  } catch {
    return url;
  }
}

// ---- tabs ------------------------------------------------------------------

async function notifyTabs(msg) {
  const tabs = await chrome.tabs.query({});
  for (const tab of tabs) chrome.tabs.sendMessage(tab.id, msg).catch(() => {});
}

// ---- bridge ----------------------------------------------------------------

function connect() {
  try {
    ws = new WebSocket(BRIDGE_URL);
  } catch {
    scheduleReconnect();
    return;
  }
  ws.onopen = () => {
    retryMs = 1000;
  };
  ws.onmessage = (e) => onBridgeMessage(JSON.parse(e.data));
  ws.onclose = () => {
    if (connected) notifyTabs({ type: "bridge", connected: false });
    connected = false;
    ws = null;
    for (const [, p] of pending) {
      clearTimeout(p.timer);
      p.resolve({ type: "error", message: "Bridge disconnected." });
    }
    pending.clear();
    scheduleReconnect();
  };
  ws.onerror = () => {};
}

function scheduleReconnect() {
  setTimeout(connect, retryMs);
  retryMs = Math.min(retryMs * 2, 15000);
}

function request(msg, timeoutMs = 10000) {
  return new Promise((resolve) => {
    if (!ws || ws.readyState !== WebSocket.OPEN) return resolve({ type: "error", message: "Bridge not connected." });
    const id = nextId++;
    const timer = setTimeout(() => {
      pending.delete(id);
      resolve({ type: "error", message: "Bridge did not answer." });
    }, timeoutMs);
    pending.set(id, { resolve, timer });
    ws.send(JSON.stringify({ ...msg, id }));
  });
}

async function onBridgeMessage(msg) {
  if (msg.replyTo && pending.has(msg.replyTo)) {
    const p = pending.get(msg.replyTo);
    pending.delete(msg.replyTo);
    clearTimeout(p.timer);
    p.resolve(msg);
    return;
  }
  switch (msg.type) {
    case "hello":
      connected = true;
      notifyTabs({ type: "bridge", connected: true });
      sendQueued();
      break;
    case "ping":
      ws?.send(JSON.stringify({ type: "pong" }));
      break;
    case "progress":
      await updateComment(msg.commentId, { status: "working", progress: { text: msg.text, step: msg.step, elapsed: msg.elapsed } });
      break;
    case "done": {
      const c = (await loadComments())[msg.commentId];
      if (c?.mode === "ask") {
        // Answers stay open until the user resolves them or asks a follow-up.
        await updateComment(msg.commentId, { status: "answered", answer: msg.answer || msg.summary, summary: msg.summary, progress: null });
        break;
      }
      const { autoResolve = true } = await chrome.storage.local.get("autoResolve");
      await updateComment(msg.commentId, {
        status: autoResolve ? "resolved" : "done",
        summary: msg.summary,
        files: msg.files,
        resolvedAt: Date.now(),
        progress: null,
      });
      break;
    }
    case "failed":
      await updateComment(msg.commentId, { status: "failed", reason: msg.reason, progress: null });
      break;
  }
}

// Sends every queued comment, grouped by page, once the bridge is back.
async function sendQueued() {
  const comments = await loadComments();
  const byPage = new Map();
  for (const c of Object.values(comments)) {
    if (c.status !== "queued") continue;
    if (!byPage.has(c.pageUrl)) byPage.set(c.pageUrl, []);
    byPage.get(c.pageUrl).push(c);
  }
  for (const [url, list] of byPage) await sendBatch(url, list);
}

async function noProjectFor(url) {
  const { noProject = {} } = await chrome.storage.local.get("noProject");
  try {
    return Boolean(noProject[new URL(url).origin]);
  } catch {
    return false;
  }
}

async function projectFor(url) {
  if (!connected || (await noProjectFor(url))) return null;
  return (await request({ type: "resolveProject", url })).project || null;
}

async function sendBatch(url, list) {
  if (!list.length) return { ok: true, sent: 0 };
  if (!connected) {
    for (const c of list) await updateComment(c.id, { status: "queued" });
    return { ok: true, queued: list.length };
  }
  for (const c of list) await updateComment(c.id, { status: "working", sentAt: Date.now(), reason: null });
  const res = await request({
    type: "sendBatch",
    url,
    noProject: await noProjectFor(url),
    comments: list.map(({ id, text, mode, selector, html, pageUrl, thread }) => ({ id, text, mode, selector, html, url: pageUrl, thread: thread || [] })),
  });
  if (res.type === "error") {
    for (const c of list) await updateComment(c.id, { status: "failed", reason: res.message });
    return { ok: false, error: res.message };
  }
  return { ok: true, sent: list.length };
}

// ---- messages from content scripts ----------------------------------------

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  handle(msg, sender).then(sendResponse);
  return true;
});

async function handle(msg, sender) {
  switch (msg.type) {
    case "getState": {
      const key = pageKey(msg.url);
      const comments = Object.values(await loadComments()).filter((c) => c.page === key);
      return { connected, project: await projectFor(msg.url), noProject: await noProjectFor(msg.url), comments };
    }
    case "getPopupState": {
      const key = pageKey(msg.url);
      const all = Object.values(await loadComments());
      const open = all.filter((c) => c.page === key && c.status !== "resolved").sort((a, b) => a.createdAt - b.createdAt);
      const resolved = all.filter((c) => c.status === "resolved").sort((a, b) => (b.resolvedAt || 0) - (a.resolvedAt || 0));
      const detected = connected ? (await request({ type: "resolveProject", url: msg.url })).project || null : null;
      const noProject = await noProjectFor(msg.url);
      return { connected, detected, project: noProject ? null : detected, noProject, open, resolved };
    }
    case "setNoProject": {
      const { noProject = {} } = await chrome.storage.local.get("noProject");
      const origin = new URL(msg.url).origin;
      if (msg.value) noProject[origin] = true;
      else delete noProject[origin];
      await chrome.storage.local.set({ noProject });
      notifyTabs({ type: "bridge" });
      return { ok: true };
    }
    case "reply": {
      const c = (await loadComments())[msg.id];
      if (!c) return { ok: false };
      const thread = [...(c.thread || []), { role: "user", text: c.text }];
      if (c.answer) thread.push({ role: "agent", text: c.answer });
      const updated = await updateComment(msg.id, { thread, text: msg.text, answer: null, summary: null });
      return sendBatch(updated.pageUrl, [updated]);
    }
    case "addDraft": {
      const comments = await loadComments();
      const c = { ...msg.comment, page: pageKey(msg.comment.pageUrl), status: "draft", createdAt: Date.now() };
      comments[c.id] = c;
      await saveComments(comments);
      return c;
    }
    case "removeComment": {
      const comments = await loadComments();
      delete comments[msg.id];
      await saveComments(comments);
      return { ok: true };
    }
    case "resolve":
      return updateComment(msg.id, { status: "resolved", resolvedAt: Date.now() });
    case "retry": {
      const c = (await loadComments())[msg.id];
      return c ? sendBatch(c.pageUrl, [c]) : { ok: false };
    }
    case "sendDrafts": {
      const key = pageKey(msg.url);
      const drafts = Object.values(await loadComments()).filter((c) => c.page === key && c.status === "draft");
      return sendBatch(msg.url, drafts);
    }
    case "stop":
      await request({ type: "stop", commentId: msg.id });
      return updateComment(msg.id, { status: "failed", reason: "Stopped.", progress: null });
    default:
      return { ok: false, error: "unknown message" };
  }
}

// ---- toggle ----------------------------------------------------------------

async function toggle(tab) {
  if (tab?.id != null) chrome.tabs.sendMessage(tab.id, { type: "toggle" }).catch(() => {});
}
chrome.commands.onCommand.addListener(async (command, tab) => {
  if (command !== "toggle-tweak") return;
  toggle(tab || (await chrome.tabs.query({ active: true, currentWindow: true }))[0]);
});

connect();
