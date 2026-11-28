// Tweak overlay: drawn in a closed shadow root so the page's CSS can't reach it.
// Nothing is added to the page until Tweak is opened (⌥⇧C or the toolbar icon).
(() => {
  if (window.__tweak) return;
  window.__tweak = true;

  const RESOLVED_LINGER_MS = 4000;

  const state = {
    open: false,
    picking: false,
    showResolved: false,
    connected: false,
    project: null,
    noProject: false,
    comments: new Map(), // id -> comment
    composer: null, // {el, selector, rect}
  };

  let host, root, ui;

  // ---- helpers -------------------------------------------------------------

  const h = (tag, attrs = {}, ...children) => {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
      else if (v === true) el.setAttribute(k, "");
      else if (v !== false && v != null) el.setAttribute(k, v);
    }
    for (const c of children.flat()) if (c != null && c !== false) el.append(c);
    return el;
  };

  const send = (msg) => chrome.runtime.sendMessage(msg).catch(() => null);
  const pageUrl = () => location.href.split("#")[0];
  const pageKey = () => location.origin + location.pathname + location.search;

  function cssPath(el) {
    if (el.id && document.querySelectorAll(`#${CSS.escape(el.id)}`).length === 1) return `#${CSS.escape(el.id)}`;
    const parts = [];
    let node = el;
    while (node && node.nodeType === 1 && node !== document.body && node !== document.documentElement) {
      if (node.id && document.querySelectorAll(`#${CSS.escape(node.id)}`).length === 1) {
        parts.unshift(`#${CSS.escape(node.id)}`);
        break;
      }
      const tag = node.tagName.toLowerCase();
      const sibs = node.parentElement ? [...node.parentElement.children].filter((s) => s.tagName === node.tagName) : [];
      parts.unshift(sibs.length > 1 ? `${tag}:nth-of-type(${sibs.indexOf(node) + 1})` : tag);
      node = node.parentElement;
    }
    if (parts[0]?.startsWith("#")) return parts.join(" > ");
    return ["body", ...parts].join(" > ");
  }

  const find = (selector) => {
    try {
      return document.querySelector(selector);
    } catch {
      return null;
    }
  };

  const isTyping = (e) => {
    const path = e.composedPath();
    return path.some((n) => n instanceof HTMLElement && (n.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(n.tagName)));
  };

  const isOurs = (e) => e.composedPath().includes(host);

  const visible = (c) =>
    c.status !== "resolved" || state.showResolved || Date.now() - (c.resolvedAt || 0) < RESOLVED_LINGER_MS;

  // ---- mount ---------------------------------------------------------------

  function mount() {
    host = h("tweak-root");
    host.style.cssText = "all: initial; position: fixed; inset: 0; z-index: 2147483647; pointer-events: none;";
    root = host.attachShadow({ mode: "closed" });
    root.append(h("style", {}, STYLE));
    ui = {
      hover: h("div", { class: "hover" }),
      pins: h("div", { class: "pins" }),
      layer: h("div", { class: "layer" }),
      toolbar: h("div", { class: "toolbar", role: "toolbar", "aria-label": "Tweak" }),
    };
    root.append(ui.hover, ui.pins, ui.layer, ui.toolbar);
    document.documentElement.append(host);
  }

  async function open() {
    if (!host) mount();
    host.style.display = "";
    state.open = true;
    await refresh();
  }

  function close() {
    state.open = false;
    stopPicking();
    closeComposer();
    if (host) host.style.display = "none";
  }

  async function refresh() {
    const res = await send({ type: "getState", url: pageUrl() });
    if (!res) return;
    state.connected = res.connected;
    state.project = res.project;
    state.noProject = res.noProject;
    state.comments = new Map(res.comments.map((c) => [c.id, c]));
    render();
  }

  // ---- toolbar -------------------------------------------------------------

  function renderToolbar() {
    const drafts = [...state.comments.values()].filter((c) => c.status === "draft");
    const label = !state.connected
      ? h("span", { class: "tb-label warn", title: "Run `npx tweak connect` in a terminal" }, "Agent not connected")
      : state.project && !state.noProject
        ? h("span", { class: "tb-label mono", title: state.project.folder }, state.project.branch || state.project.name)
        : h("span", { class: "tb-label", title: "Edit works only on sites running on your machine" }, "No project");

    const parts = [
      h(
        "button",
        { class: `tb-btn comment ${state.picking ? "on" : ""}`, "aria-label": "Comment (C)", title: "Comment (C)", onclick: () => (state.picking ? stopPicking() : startPicking()) },
        h("span", { class: "bubble" }),
      ),
      label,
      drafts.length
        ? h("span", { class: "tb-label strong" }, `${drafts.length} draft${drafts.length > 1 ? "s" : ""}`)
        : null,
      drafts.length ? h("button", { class: "tb-send", title: "Send all drafts (⌘↵)", onclick: sendDrafts }, "Send") : null,
      h("button", { class: "tb-btn close", "aria-label": "Hide Tweak (Esc)", title: "Hide Tweak (Esc)", onclick: close }, "×"),
    ];
    ui.toolbar.replaceChildren(...parts.filter(Boolean));
  }

  async function sendDrafts() {
    const res = await send({ type: "sendDrafts", url: pageUrl() });
    if (res && !res.ok && res.error) toast(res.error);
    await refresh();
  }

  // ---- picking -------------------------------------------------------------

  function startPicking() {
    closeComposer();
    state.picking = true;
    document.addEventListener("mousemove", onPickMove, true);
    document.addEventListener("click", onPickClick, true);
    renderToolbar();
  }

  function stopPicking() {
    state.picking = false;
    document.removeEventListener("mousemove", onPickMove, true);
    document.removeEventListener("click", onPickClick, true);
    if (ui) ui.hover.style.display = "none";
    if (ui) renderToolbar();
  }

  function onPickMove(e) {
    if (isOurs(e)) return (ui.hover.style.display = "none");
    const el = document.elementFromPoint(e.clientX, e.clientY);
    if (!el || el === host) return;
    placeBox(ui.hover, el.getBoundingClientRect());
  }

  function onPickClick(e) {
    if (isOurs(e)) return;
    e.preventDefault();
    e.stopPropagation();
    const el = document.elementFromPoint(e.clientX, e.clientY);
    if (!el || el === host) return;
    stopPicking();
    openComposer(el);
  }

  function placeBox(box, r) {
    Object.assign(box.style, { display: "block", left: `${r.left}px`, top: `${r.top}px`, width: `${r.width}px`, height: `${r.height}px` });
  }

  // ---- composer ------------------------------------------------------------

  function openComposer(el) {
    const selector = cssPath(el);
    const canEdit = Boolean(state.project);
    let mode = canEdit ? "edit" : "ask";
    const outline = h("div", { class: "outline" });
    const text = h("textarea", { class: "c-text", "aria-label": "Comment", rows: 3 });
    const askBtn = h("button", { class: "seg", onclick: () => setMode("ask") }, "Ask");
    const editBtn = h(
      "button",
      { class: "seg", disabled: !canEdit, "aria-describedby": canEdit ? null : "edit-why", onclick: () => setMode("edit") },
      canEdit ? null : h("span", { class: "lock", "aria-hidden": "true" }),
      "Edit",
    );
    const why = canEdit
      ? null
      : h("div", { class: "why", id: "edit-why", role: "tooltip" }, "Edit works only on sites running on your machine, where your agent can change the code.");
    const add = h("button", { class: "c-add", onclick: () => addDraft() }, "Add ", h("span", { class: "dim" }, "↵"));
    const box = h(
      "div",
      { class: "composer card" },
      text,
      h("div", { class: "c-foot" }, h("div", { class: "segs", role: "group", "aria-label": "Mode (Tab to switch)" }, askBtn, editBtn, why), add),
    );
    function setMode(m) {
      if (m === "edit" && !canEdit) return;
      mode = m;
      askBtn.setAttribute("aria-pressed", String(m === "ask"));
      editBtn.setAttribute("aria-pressed", String(m === "edit"));
      outline.classList.toggle("ask", m === "ask");
      text.placeholder = m === "ask" ? "Ask about this…" : "What should change?";
      text.focus();
    }
    text.addEventListener("keydown", (e) => {
      e.stopPropagation();
      if (e.key === "Tab") {
        e.preventDefault();
        setMode(mode === "ask" ? "edit" : "ask");
      } else if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
        e.preventDefault();
        addDraft().then(sendDrafts);
      } else if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        addDraft();
      } else if (e.key === "Escape") closeComposer();
    });
    ui.layer.replaceChildren(outline, box);
    state.composer = { el, selector, outline, box, text };
    positionComposer();
    setMode(mode);

    async function addDraft() {
      const value = text.value.trim();
      if (!value) return text.focus();
      const comment = {
        id: `c_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 6)}`,
        text: value,
        mode,
        selector,
        html: el.outerHTML.slice(0, 8000),
        pageUrl: pageUrl(),
      };
      const saved = await send({ type: "addDraft", comment });
      if (saved) state.comments.set(saved.id, saved);
      closeComposer();
      render();
      if (saved && mode === "edit") capture(el, saved.id, "before");
    }
  }

  function positionComposer() {
    const c = state.composer;
    if (!c) return;
    const r = c.el.getBoundingClientRect();
    placeBox(c.outline, r);
    const w = 340;
    const left = Math.min(Math.max(8, r.right - w), window.innerWidth - w - 8);
    const below = r.top + 24 + 150 < window.innerHeight;
    const top = below ? Math.max(8, Math.min(r.top + 24, window.innerHeight - 170)) : Math.max(8, r.top - 160);
    Object.assign(c.box.style, { left: `${left}px`, top: `${top}px` });
  }

  function closeComposer() {
    state.composer = null;
    if (ui) ui.layer.replaceChildren();
  }

  // ---- pins ----------------------------------------------------------------

  const STATUS_TEXT = { draft: "Draft", queued: "Queued", working: "Working", failed: "Failed", resolved: "Resolved", done: "Done", answered: "Answered" };

  function renderPins() {
    const list = [...state.comments.values()].filter((c) => c.page === pageKey() && visible(c));
    let n = 0;
    ui.pins.replaceChildren(
      ...list.map((c) => {
        n += 1;
        const el = find(c.selector);
        const pin = h("div", { class: `pin ${c.status} ${c.mode === "ask" ? "ask" : ""}`, role: "img", "aria-label": `Comment ${n}, ${STATUS_TEXT[c.status]}`, "data-id": c.id }, c.status === "draft" ? String(n) : "");
        if (!el) pin.classList.add("orphan");
        pin.addEventListener("mouseenter", () => showCard(c, pin));
        pin.addEventListener("click", () => showCard(c, pin, true));
        return pin;
      }),
    );
    positionPins();
  }

  function positionPins() {
    if (!ui) return;
    let orphanY = 16;
    for (const pin of ui.pins.children) {
      const c = state.comments.get(pin.dataset.id);
      const el = c && find(c.selector);
      if (el) {
        const r = el.getBoundingClientRect();
        pin.style.left = `${Math.min(window.innerWidth - 34, Math.max(4, r.right - 13))}px`;
        pin.style.top = `${Math.min(window.innerHeight - 34, Math.max(4, r.top - 13))}px`;
      } else {
        pin.style.left = `${window.innerWidth - 40}px`;
        pin.style.top = `${orphanY}px`;
        orphanY += 34;
      }
    }
  }

  let cardFor = null;
  function showCard(c, pin, sticky = false) {
    if (state.composer) return;
    cardFor = c.id;
    const body = [];
    for (const turn of c.thread || []) body.push(turn.role === "agent" ? h("div", { class: "k-answer md" }, markdown(turn.text)) : h("div", { class: "k-text" }, turn.text));
    body.push(h("div", { class: "k-text" }, c.text));
    const actions = [];
    if (c.status === "working") {
      body.push(h("div", { class: "k-progress" }, h("span", { class: "spin" }), c.progress ? `${c.progress.text} · step ${c.progress.step} · ${c.progress.elapsed}s` : "Starting…"));
      actions.push(h("button", { class: "k-btn danger", onclick: () => act("stop", c.id) }, "Stop"));
    } else if (c.status === "failed") {
      body.push(h("div", { class: "k-reason" }, c.reason || "Failed."));
      actions.push(h("button", { class: "k-btn", onclick: () => act("removeComment", c.id) }, "Remove"));
      actions.push(h("button", { class: "k-btn strong", onclick: () => act("retry", c.id) }, "Retry"));
    } else if (c.status === "resolved" || c.status === "done") {
      if (c.summary) body.push(h("div", { class: "k-answer" }, c.summary));
      if (c.mode !== "ask" && c.hasBefore) body.push(beforeAfter(c));
      if (c.files?.length) body.push(h("div", { class: "k-files" }, c.files.map((f) => f.split("/").pop()).join(", ")));
      if (c.status === "done") actions.push(h("button", { class: "k-btn strong", onclick: () => act("resolve", c.id) }, "Resolve"));
    } else if (c.status === "answered") {
      body.push(h("div", { class: "k-answer md" }, markdown(c.answer || "")));
      const input = h("input", { class: "k-reply", placeholder: "Reply…", "aria-label": "Reply" });
      input.addEventListener("keydown", (e) => {
        e.stopPropagation();
        if (e.key === "Enter" && input.value.trim()) send({ type: "reply", id: c.id, text: input.value.trim() }).then(refresh);
      });
      actions.push(input, h("button", { class: "k-btn strong", "aria-label": "Resolve", onclick: () => act("resolve", c.id) }, "Resolve"));
    } else if (c.status === "draft") {
      actions.push(h("button", { class: "k-btn", onclick: () => act("removeComment", c.id) }, "Remove"));
    } else if (c.status === "queued") {
      body.push(h("div", { class: "k-reason" }, "Waiting for your agent. It will be sent when the bridge is back."));
    }
    const card = h(
      "div",
      { class: `card thread ${c.status === "answered" || (c.hasBefore && (c.status === "resolved" || c.status === "done")) ? "wide" : ""}` },
      h("div", { class: "k-head" }, h("span", { class: `dot ${c.status} ${c.mode === "ask" ? "ask" : ""}` }), `${c.mode === "ask" ? "Ask · " : ""}${STATUS_TEXT[c.status]}`),
      ...body,
      actions.length ? h("div", { class: "k-foot" }, ...actions) : null,
    );
    const r = pin.getBoundingClientRect();
    const w = card.classList.contains("wide") ? 400 : 320;
    const left = r.right + 8 + w > window.innerWidth - 8 ? r.left - w - 8 : r.right + 8;
    Object.assign(card.style, { left: `${Math.max(8, left)}px`, top: `${Math.max(8, Math.min(r.top, window.innerHeight - 320))}px` });
    ui.layer.replaceChildren(card);
    if (!sticky) {
      const hide = (e) => {
        if (e.relatedTarget && (card.contains(e.relatedTarget) || pin.contains(e.relatedTarget))) return;
        if (cardFor === c.id && !state.composer) ui.layer.replaceChildren();
        cardFor = null;
      };
      pin.addEventListener("mouseleave", hide, { once: true });
      card.addEventListener("mouseleave", hide);
    }
  }

  async function act(type, id) {
    const res = await send({ type, id });
    if (res && res.ok === false && res.error) toast(res.error);
    ui.layer.replaceChildren();
    cardFor = null;
    await refresh();
  }

  // Small, safe Markdown: ``` code blocks, `inline code`, **bold**, paragraphs. Builds DOM nodes, never HTML strings.
  function markdown(src) {
    const out = [];
    const chunks = String(src).split(/```[\w-]*\n?/);
    chunks.forEach((chunk, i) => {
      if (i % 2 === 1) return out.push(h("pre", {}, chunk.replace(/\n$/, "")));
      for (const para of chunk.split(/\n{2,}/)) {
        if (!para.trim()) continue;
        const p = h("p");
        for (const part of para.split(/(`[^`]+`|\*\*[^*]+\*\*)/)) {
          if (/^`[^`]+`$/.test(part)) p.append(h("code", {}, part.slice(1, -1)));
          else if (/^\*\*[^*]+\*\*$/.test(part)) p.append(h("strong", {}, part.slice(2, -2)));
          else if (part) p.append(part);
        }
        out.push(p);
      }
    });
    return out;
  }

  function toast(message, action) {
    if (!root) return;
    const t = h(
      "div",
      { class: `toast ${action ? "has-action" : ""}`, role: "status" },
      message,
      action ? h("button", { class: "toast-btn", onclick: () => (t.remove(), action.run()) }, action.label) : null,
    );
    root.append(t);
    setTimeout(() => t.remove(), action ? 8000 : 4000);
  }

  // ---- before / after --------------------------------------------------------

  const nextFrame = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

  // Screenshots the part of the element that is on screen, with Tweak's own UI hidden.
  async function capture(el, id, which) {
    const r = el.getBoundingClientRect();
    const x = Math.max(0, r.left);
    const y = Math.max(0, r.top);
    const width = Math.min(window.innerWidth, r.right) - x;
    const height = Math.min(window.innerHeight, r.bottom) - y;
    if (width < 4 || height < 4) return false;
    if (host) host.style.visibility = "hidden";
    await nextFrame();
    const res = await send({ type: "capture", id, which, rect: { x, y, width, height }, dpr: window.devicePixelRatio });
    if (host) host.style.visibility = "";
    return Boolean(res?.ok);
  }

  let afterBusy = false;
  let afterPending = 0;
  // Takes the "after" picture for finished Edit comments whose element is on screen.
  async function captureAfters() {
    if (afterBusy || document.visibilityState !== "visible") return;
    afterBusy = true;
    try {
      const list = (await send({ type: "pendingAfter", url: pageUrl() })) || [];
      let left = 0;
      for (const c of list) {
        const el = find(c.selector);
        const r = el?.getBoundingClientRect();
        if (!el || r.bottom < 0 || r.top > window.innerHeight) {
          left += 1;
          continue;
        }
        if (!(await capture(el, c.id, "after"))) left += 1;
        await new Promise((res) => setTimeout(res, 600)); // Chrome allows ~2 captures a second
      }
      afterPending = left;
    } finally {
      afterBusy = false;
    }
  }

  let lastMutationAt = 0;
  // After the agent finishes, wait for the page to change (hot reload), then take the "after" picture.
  async function onEditFinished(c) {
    const doneAt = Date.now();
    const deadline = doneAt + 4000;
    while (Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 400));
      if (lastMutationAt > doneAt && Date.now() - lastMutationAt > 800) break;
    }
    if (lastMutationAt > doneAt) return captureAfters();
    if (state.open) toast("Done. Reload to see the change.", { label: "Reload", run: () => location.reload() });
  }

  function beforeAfter(c) {
    let imgs = {};
    const img = h("img", { class: "ba-img", alt: "" });
    const note = h("div", { class: "ba-note" });
    const bBtn = h("button", { class: "seg", onclick: () => show("before") }, "Before");
    const aBtn = h("button", { class: "seg", onclick: () => show("after") }, "After");
    function show(which) {
      bBtn.setAttribute("aria-pressed", String(which === "before"));
      aBtn.setAttribute("aria-pressed", String(which === "after"));
      const src = imgs[which];
      img.style.display = src ? "" : "none";
      if (src) {
        img.src = src;
        img.alt = `${which === "before" ? "Before" : "After"}: ${c.text}`;
      }
      note.textContent =
        which === "after" && !src ? "The after picture is taken once the page shows the change. Reload if it hasn't." : "Hold B on the page to see it as it was.";
    }
    send({ type: "getImages", id: c.id }).then((r) => {
      imgs = r || {};
      show(imgs.after ? "after" : "before");
    });
    return h("div", { class: "ba" }, h("div", { class: "segs", role: "group", "aria-label": "Before or after" }, bBtn, aBtn), img, note);
  }

  // Hold B: lay the "before" pictures over the page where those elements are now.
  let beforeLayer = null;
  async function showBefores() {
    if (beforeLayer) return;
    beforeLayer = h("div", { class: "befores" });
    root.append(beforeLayer);
    const list = [...state.comments.values()].filter((c) => c.page === pageKey() && c.hasBefore && c.mode !== "ask" && c.status !== "draft");
    for (const c of list) {
      const el = find(c.selector);
      const imgs = await send({ type: "getImages", id: c.id });
      if (!el || !imgs?.before || !beforeLayer) continue;
      const r = el.getBoundingClientRect();
      const size = c.beforeRect || { width: r.width, height: r.height };
      const img = h("img", { class: "before-img", alt: `Before: ${c.text}`, src: imgs.before });
      Object.assign(img.style, { left: `${Math.max(0, r.left)}px`, top: `${Math.max(0, r.top)}px`, width: `${size.width}px`, height: `${size.height}px` });
      beforeLayer.append(img);
    }
    if (!list.length) toast("No changes with a before picture on this page yet.");
  }
  function hideBefores() {
    beforeLayer?.remove();
    beforeLayer = null;
  }

  function render() {
    if (!state.open) return;
    renderToolbar();
    renderPins();
  }

  // ---- events --------------------------------------------------------------

  chrome.runtime.onMessage.addListener((msg) => {
    if (msg.type === "toggle") state.open ? close() : open();
    else if (msg.type === "pick") open().then(startPicking);
    else if (msg.type === "focus") {
      open().then(() => {
        const c = state.comments.get(msg.id);
        if (c?.status === "resolved" && !state.showResolved) {
          state.showResolved = true;
          render();
        }
        const el = c && find(c.selector);
        if (el) el.scrollIntoView({ block: "center", behavior: "smooth" });
        setTimeout(() => {
          positionPins();
          const pin = ui.pins.querySelector(`[data-id="${msg.id}"]`);
          if (c && pin) showCard(c, pin, true);
        }, 400);
      });
    }
    else if (msg.type === "comment") {
      if (msg.comment.page !== pageKey()) return;
      const prev = state.comments.get(msg.comment.id);
      const finished = (s) => s === "resolved" || s === "done";
      if (msg.comment.mode !== "ask" && finished(msg.comment.status) && !finished(prev?.status) && !msg.comment.hasAfter) onEditFinished(msg.comment);
      if (!state.open) return;
      state.comments.set(msg.comment.id, msg.comment);
      render();
      if (cardFor === msg.comment.id) {
        const pin = ui.pins.querySelector(`[data-id="${msg.comment.id}"]`);
        if (pin) showCard(msg.comment, pin, true);
      }
      if (msg.comment.status === "resolved") setTimeout(render, RESOLVED_LINGER_MS + 50);
    } else if (msg.type === "bridge") refresh();
  });

  document.addEventListener(
    "keydown",
    (e) => {
      // Keys typed inside our own UI (the comment box) are handled there.
      if (!state.open || isOurs(e) || isTyping(e) || e.altKey) return;
      const key = e.key.toLowerCase();
      if (key === "escape") {
        if (state.composer) closeComposer();
        else if (state.picking) stopPicking();
        else close();
      } else if (key === "enter" && (e.metaKey || e.ctrlKey)) sendDrafts();
      else if (e.metaKey || e.ctrlKey) return;
      else if (key === "c") state.picking ? stopPicking() : startPicking();
      else if (key === "h") {
        state.showResolved = !state.showResolved;
        render();
      } else if (key === "b") {
        if (!e.repeat) showBefores();
      } else return;
      e.preventDefault();
      e.stopPropagation();
    },
    true,
  );

  document.addEventListener(
    "keyup",
    (e) => {
      if (e.key.toLowerCase() === "b") hideBefores();
    },
    true,
  );
  window.addEventListener("blur", hideBefores);

  let raf = 0;
  const reposition = () => {
    cancelAnimationFrame(raf);
    raf = requestAnimationFrame(() => {
      if (!state.open) return;
      positionPins();
      positionComposer();
    });
  };
  window.addEventListener("scroll", reposition, true);
  window.addEventListener("resize", reposition);
  new MutationObserver((records) => {
    if (records.some((m) => m.target !== host)) lastMutationAt = Date.now();
    reposition();
  }).observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });

  // "After" pictures: on load (after a reload), when the tab comes back, and when a pending element scrolls into view.
  setTimeout(captureAfters, 1500);
  document.addEventListener("visibilitychange", () => setTimeout(captureAfters, 500));
  let scrollTimer = 0;
  window.addEventListener(
    "scroll",
    () => {
      if (!afterPending) return;
      clearTimeout(scrollTimer);
      scrollTimer = setTimeout(captureAfters, 400);
    },
    true,
  );

  // ---- style ---------------------------------------------------------------

  const STYLE = `
  :host { all: initial; }
  * { box-sizing: border-box; font-family: Inter, ui-sans-serif, system-ui, -apple-system, sans-serif; }
  button { font: inherit; cursor: pointer; }
  .hover, .outline { position: fixed; display: none; border: 2px solid #C2410C; border-radius: 6px; pointer-events: none; }
  .hover { background: rgba(194,65,12,.06); }
  .outline { display: block; }
  .pins, .layer { position: fixed; inset: 0; pointer-events: none; }
  .pin { position: fixed; width: 26px; height: 26px; border-radius: 13px 13px 13px 3px; pointer-events: auto; cursor: pointer;
    display: flex; align-items: center; justify-content: center; font: 700 12px Inter, system-ui, sans-serif; color: #fff;
    box-shadow: 0 2px 6px rgba(23,24,26,.25); transition: transform .12s; }
  .pin:hover { transform: scale(1.1); }
  .pin.draft { background: #fff; border: 2px solid #C2410C; color: #C2410C; }
  .pin.queued { background: #A9ABB0; }
  .pin.working { background: #2563EB; box-shadow: 0 0 0 4px rgba(37,99,235,.2); animation: pulse 1.6s ease-in-out infinite; }
  .pin.failed { background: #DC2626; }
  .pin.resolved, .pin.done { background: #15803D; }
  .pin.draft.ask { border-color: #F59E0B; color: #B45309; }
  .pin.answered { background: #F59E0B; }
  .outline.ask { border-color: #F59E0B; }
  .segs { position: relative; display: flex; background: #F3F3F1; border-radius: 8px; padding: 2px; }
  .seg { height: 28px; padding: 0 10px; border: 0; border-radius: 6px; background: transparent; font-size: 12px; font-weight: 500; color: #5C5F66; display: flex; align-items: center; gap: 4px; }
  .seg[aria-pressed="true"] { background: #fff; color: #17181A; font-weight: 600; box-shadow: 0 1px 2px rgba(23,24,26,.12); }
  .seg:disabled { color: #A9ABB0; cursor: not-allowed; }
  .lock { width: 9px; height: 8px; border: 2px solid #A9ABB0; border-radius: 2px; position: relative; margin-top: 3px; }
  .lock::before { content: ""; position: absolute; left: 0; top: -6px; width: 5px; height: 5px; border: 2px solid #A9ABB0; border-bottom: 0; border-radius: 4px 4px 0 0; }
  .why { display: none; position: absolute; left: 0; top: 36px; width: 230px; background: #17181A; color: #fff; font-size: 12px; line-height: 1.45; padding: 8px 10px; border-radius: 8px; z-index: 1; }
  .segs:hover .why { display: block; }
  .dot.answered { background: #F59E0B; }
  .thread.wide { width: 400px; }
  .md p { margin: 0 0 8px; }
  .md code { font: 500 12.5px ui-monospace, 'JetBrains Mono', monospace; background: #F3F3F1; padding: 1px 4px; border-radius: 4px; }
  .md pre { margin: 0 0 8px; background: #F6F6F4; border-radius: 8px; padding: 10px 12px; font: 12px/1.6 ui-monospace, 'JetBrains Mono', monospace; white-space: pre; overflow-x: auto; max-height: 220px; }
  .k-answer.md { max-height: 320px; overflow-y: auto; }
  .k-reply { flex: 1; height: 32px; border: 0; outline: none; padding: 0 8px; font: 400 13px Inter, system-ui, sans-serif; color: #17181A; }
  .pin.orphan { opacity: .6; }
  @keyframes pulse { 50% { box-shadow: 0 0 0 7px rgba(37,99,235,.08); } }
  @media (prefers-reduced-motion: reduce) { .pin.working { animation: none; } }
  .card { position: fixed; width: 320px; background: #fff; color: #17181A; border-radius: 14px 14px 14px 4px; pointer-events: auto;
    box-shadow: 0 12px 40px rgba(23,24,26,.18), 0 0 0 1px rgba(23,24,26,.06); font-size: 14px; line-height: 1.45; overflow: hidden; }
  .composer { width: 340px; overflow: visible; }
  .c-text { display: block; width: 100%; border: 0; outline: none; resize: none; padding: 14px 16px 4px; font: 400 14px/1.45 Inter, system-ui, sans-serif; color: #17181A; background: transparent; }
  .c-foot { display: flex; align-items: center; justify-content: space-between; padding: 8px 8px 8px 12px; }
  .c-mode { font: 600 12px Inter, system-ui, sans-serif; color: #5C5F66; background: #F3F3F1; padding: 6px 10px; border-radius: 6px; }
  .c-add { height: 32px; padding: 0 12px; border-radius: 8px; border: 0; background: #F3F3F1; font-weight: 600; font-size: 12px; color: #17181A; }
  .dim { color: #5C5F66; font-weight: 500; }
  .thread { padding-bottom: 0; }
  .k-head { display: flex; align-items: center; gap: 8px; padding: 12px 16px 0; font-size: 12px; font-weight: 600; color: #5C5F66; }
  .dot { width: 8px; height: 8px; border-radius: 4px; background: #A9ABB0; }
  .dot.draft { background: #fff; box-shadow: inset 0 0 0 2px #C2410C; }
  .dot.working { background: #2563EB; } .dot.failed { background: #DC2626; } .dot.resolved, .dot.done { background: #15803D; }
  .k-text { padding: 6px 16px 12px; color: #5C5F66; }
  .k-answer { padding: 0 16px 8px; }
  .k-files { padding: 0 16px 12px; font: 500 12px ui-monospace, 'JetBrains Mono', monospace; color: #8A8D93; }
  .k-reason { padding: 0 16px 12px; color: #991B1B; font-size: 13px; }
  .k-progress { display: flex; align-items: center; gap: 8px; padding: 0 16px 12px; font-size: 13px; }
  .spin { width: 12px; height: 12px; border-radius: 6px; border: 2px solid #BFDBFE; border-top-color: #2563EB; animation: spin .8s linear infinite; }
  @keyframes spin { to { transform: rotate(360deg); } }
  .k-foot { display: flex; justify-content: flex-end; gap: 4px; padding: 8px; border-top: 1px solid #ECECE9; }
  .k-btn { height: 32px; padding: 0 10px; border-radius: 8px; border: 0; background: transparent; font-size: 12px; font-weight: 500; color: #5C5F66; }
  .k-btn:hover { background: #F3F3F1; }
  .k-btn.strong { color: #17181A; font-weight: 600; }
  .k-btn.danger { color: #B91C1C; }
  .toolbar { position: fixed; left: 50%; bottom: 24px; transform: translateX(-50%); display: flex; align-items: center; gap: 2px; padding: 4px;
    background: #17181A; border-radius: 12px; box-shadow: 0 8px 24px rgba(0,0,0,.25); pointer-events: auto; }
  .tb-btn { width: 44px; height: 44px; border: 0; border-radius: 9px; background: transparent; display: flex; align-items: center; justify-content: center; color: #8A8D93; font-size: 20px; }
  .tb-btn:hover { background: #2A2C31; }
  .tb-btn.comment { background: #C2410C; }
  .tb-btn.comment.on { box-shadow: inset 0 0 0 2px #fff; }
  .tb-btn.close { width: 36px; font-size: 18px; }
  .bubble { width: 16px; height: 16px; border-radius: 8px 8px 8px 2px; background: #fff; }
  .tb-label { padding: 0 10px; font-size: 12px; font-weight: 500; color: #C4C6CB; white-space: nowrap; }
  .tb-label.mono { font-family: ui-monospace, 'JetBrains Mono', monospace; }
  .tb-label.strong { color: #fff; font-size: 13px; }
  .tb-label.warn { color: #FCA5A5; }
  .tb-send { height: 44px; padding: 0 14px; border: 0; border-radius: 9px; background: #fff; color: #17181A; font-size: 13px; font-weight: 600; }
  .ba { padding: 0 16px 12px; display: flex; flex-direction: column; gap: 8px; align-items: flex-start; }
  .ba-img { max-width: 100%; max-height: 220px; border-radius: 8px; box-shadow: 0 0 0 1px #ECECE9; background: #fff; }
  .ba-note { font-size: 12px; color: #8A8D93; }
  .befores { position: fixed; inset: 0; pointer-events: none; }
  .before-img { position: fixed; box-shadow: 0 0 0 2px #C2410C, 0 8px 24px rgba(23,24,26,.2); background: #fff; }
  .toast.has-action { display: flex; align-items: center; gap: 12px; pointer-events: auto; }
  .toast-btn { height: 28px; padding: 0 10px; border: 0; border-radius: 6px; background: #fff; color: #17181A; font-size: 12px; font-weight: 600; }
  .toast { position: fixed; left: 50%; bottom: 84px; transform: translateX(-50%); max-width: 420px; background: #17181A; color: #fff;
    padding: 10px 14px; border-radius: 10px; font-size: 13px; line-height: 1.4; pointer-events: none; box-shadow: 0 8px 24px rgba(0,0,0,.25); }
  `;
})();
