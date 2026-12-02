// Tweak's dev helper, served by the bridge at /tweak.js. Add it to your app in
// development only:
//   <script src="http://127.0.0.1:47321/tweak.js" async></script>
// When you point at the page with the Tweak Mac app, the app asks this script what
// is at that spot on the screen and gets the element, its HTML, and the component
// and source file that render it (React, Vue, Svelte, Angular).
// It can only answer those questions: the bridge gives pages no other powers.
(() => {
  if (window.__tweakHelper) return;
  window.__tweakHelper = true;

  const script = document.currentScript;
  const base = new URL(script && script.src ? script.src : "http://127.0.0.1:47321/tweak.js");
  const socketURL = `ws://${base.host}`;
  const MAX_HTML = 4000;

  // Screen point → page point. A mouse event carries both, so the gap between them is
  // exactly where the page sits on the screen. Before the first one, estimate it.
  let offset = null;
  addEventListener("mousemove", (e) => (offset = { x: e.screenX - e.clientX, y: e.screenY - e.clientY }), { capture: true, passive: true });
  addEventListener("pointerdown", (e) => (offset = { x: e.screenX - e.clientX, y: e.screenY - e.clientY }), { capture: true, passive: true });
  const toPage = (x, y) => {
    const o = offset || { x: screenX + (outerWidth - innerWidth) / 2, y: screenY + (outerHeight - innerHeight) };
    return { x: x - o.x, y: y - o.y };
  };

  // ---- describing an element ----------------------------------------------------

  const cssEscape = (s) => (window.CSS && CSS.escape ? CSS.escape(s) : s.replace(/[^\w-]/g, "\\$&"));

  function selectorFor(el) {
    const parts = [];
    for (let cur = el; cur && cur.nodeType === 1 && parts.length < 5; cur = cur.parentElement) {
      if (cur.id) {
        parts.unshift(`#${cssEscape(cur.id)}`);
        break;
      }
      let part = cur.localName;
      const classes = [...cur.classList].filter((c) => !/^(css|sc|jsx|svelte)-|^_|[0-9a-f]{6,}/.test(c)).slice(0, 2);
      if (classes.length) part += classes.map((c) => `.${cssEscape(c)}`).join("");
      const parent = cur.parentElement;
      if (parent) {
        const same = [...parent.children].filter((c) => c.localName === cur.localName);
        if (same.length > 1) part += `:nth-of-type(${same.indexOf(cur) + 1})`;
      }
      parts.unshift(part);
      if (cur.localName === "body") break;
    }
    return parts.join(" > ");
  }

  const trimHTML = (el) => {
    const html = el.outerHTML || "";
    return html.length > MAX_HTML ? html.slice(0, MAX_HTML) + "\n…(trimmed)" : html;
  };

  // A stack frame URL from a dev server, as a project path.
  function fileFromURL(u) {
    if (!u) return null;
    if (u.startsWith("webpack-internal:///")) return u.replace(/^webpack-internal:\/\/\/(\([^)]*\)\/)?/, "").replace(/\?.*$/, "");
    try {
      const url = new URL(u);
      if (/node_modules|\/\.vite\/deps\/|\/_next\/static\/chunks\/(main|webpack|framework)/.test(url.pathname)) return null;
      return decodeURIComponent(url.pathname.replace(/^\/@fs/, ""));
    } catch {
      return null;
    }
  }

  function firstFrame(stack) {
    for (const line of String(stack || "").split("\n")) {
      const m = line.match(/\(?((?:https?|webpack-internal):\/\/[^\s)]+?):(\d+):(\d+)\)?\s*$/);
      if (!m) continue;
      const file = fileFromURL(m[1]);
      if (file && !/react(-dom)?[.-]|scheduler|jsx-runtime|jsx-dev-runtime/.test(file)) return { file, line: Number(m[2]), approx: true };
    }
    return null;
  }

  function react(el) {
    let node = el;
    let key;
    while (node && !(key = Object.keys(node).find((k) => k.startsWith("__reactFiber$") || k.startsWith("__reactInternalInstance$")))) node = node.parentElement;
    if (!node) return null;
    const fiber = node[key];
    const nameOf = (t) => (t && (t.displayName || t.name || (t.render && (t.render.displayName || t.render.name)) || (t.type && nameOf(t.type)))) || null;
    const chain = [];
    for (let f = fiber; f && chain.length < 5; f = f.return) {
      if (typeof f.type === "function" || (f.type && typeof f.type === "object")) {
        const n = nameOf(f.type);
        if (n && !chain.includes(n)) chain.push(n);
      }
    }
    // Where the JSX for this element is written: _debugSource up to React 18, a stack in 19.
    let source = null;
    for (let f = fiber; f && !source; f = f.return) {
      if (f._debugSource) source = { file: f._debugSource.fileName, line: f._debugSource.lineNumber };
      else if (f._debugStack) source = firstFrame(f._debugStack.stack || f._debugStack);
    }
    return { framework: "React", component: chain[0] || null, chain, source };
  }

  function vue(el) {
    for (let node = el; node; node = node.parentElement) {
      const inst = node.__vueParentComponent;
      if (inst) {
        const chain = [];
        let file = null;
        for (let i = inst; i && chain.length < 5; i = i.parent) {
          const t = i.type || {};
          const n = t.name || t.__name || (t.__file && t.__file.split("/").pop().replace(/\.vue$/, ""));
          if (n) chain.push(n);
          if (!file && t.__file) file = t.__file;
        }
        return { framework: "Vue", component: chain[0] || null, chain, source: file ? { file } : null };
      }
      const v2 = node.__vue__;
      if (v2) {
        const o = v2.$options || {};
        return { framework: "Vue", component: o.name || null, chain: [o.name].filter(Boolean), source: o.__file ? { file: o.__file } : null };
      }
    }
    return null;
  }

  function svelte(el) {
    for (let node = el; node; node = node.parentElement) {
      const meta = node.__svelte_meta;
      if (meta && meta.loc) {
        const file = meta.loc.file;
        return { framework: "Svelte", component: file ? file.split("/").pop().replace(/\.svelte$/, "") : null, chain: [], source: { file, line: meta.loc.line } };
      }
    }
    return null;
  }

  function angular(el) {
    const ng = window.ng;
    if (!ng || !ng.getOwningComponent) return null;
    try {
      const c = ng.getComponent(el) || ng.getOwningComponent(el);
      if (!c) return null;
      return { framework: "Angular", component: c.constructor && c.constructor.name, chain: [], source: null };
    } catch {
      return null;
    }
  }

  function describe(el) {
    const info = react(el) || vue(el) || svelte(el) || angular(el) || { framework: null, component: null, chain: [], source: null };
    const r = el.getBoundingClientRect();
    return {
      selector: selectorFor(el),
      html: trimHTML(el),
      text: (el.innerText || "").trim().replace(/\s+/g, " ").slice(0, 300),
      ...info,
      rect: { x: r.left, y: r.top, width: r.width, height: r.height },
    };
  }

  // ---- finding what was pointed at ----------------------------------------------

  const overlap = (a, b) => {
    const w = Math.max(0, Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x));
    const h = Math.max(0, Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y));
    const inter = w * h;
    return inter / (a.width * a.height + b.width * b.height - inter || 1);
  };

  // macOS may report a box around a group rather than the innermost element: walk up
  // from the element at its middle to the one whose box matches best.
  function elementFor(rect) {
    const mid = { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 };
    let el = document.elementFromPoint(mid.x, mid.y);
    if (!el) return null;
    let best = el;
    let score = overlap(el.getBoundingClientRect(), rect);
    for (let cur = el.parentElement; cur && cur !== document.documentElement; cur = cur.parentElement) {
      const s = overlap(cur.getBoundingClientRect(), rect);
      if (s > score + 0.02) {
        best = cur;
        score = s;
      }
      if (cur.getBoundingClientRect().width > rect.width * 3) break;
    }
    return best;
  }

  function inspect(msg) {
    if (document.visibilityState !== "visible") return { found: false, reason: "hidden" };
    const tl = toPage(msg.rect.x, msg.rect.y);
    const rect = { x: tl.x, y: tl.y, width: msg.rect.width, height: msg.rect.height };
    const mid = { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 };
    if (mid.x < 0 || mid.y < 0 || mid.x > innerWidth || mid.y > innerHeight) return { found: false, reason: "outside" };
    const el = elementFor(rect);
    if (!el) return { found: false, reason: "nothing" };
    const out = { found: true, url: location.href, ...describe(el) };
    if (msg.area) {
      // What lies mostly inside the box, outermost first.
      const items = [];
      for (const child of el.querySelectorAll("*")) {
        if (items.length >= 12) break;
        const r = child.getBoundingClientRect();
        if (r.width < 4 || r.height < 4) continue;
        const inside = overlap(r, rect) > 0 && r.left >= rect.x - 4 && r.top >= rect.y - 4 && r.right <= rect.x + rect.width + 4 && r.bottom <= rect.y + rect.height + 4;
        if (inside && !items.some((i) => i.el.contains(child))) items.push({ el: child, ...describe(child) });
      }
      out.items = items.map(({ el: _el, ...rest }) => ({ ...rest, html: rest.html.slice(0, 600) }));
    }
    return out;
  }

  // ---- connection -----------------------------------------------------------------

  let ws;
  let wait = 1000;
  const hello = () => ws && ws.readyState === 1 && ws.send(JSON.stringify({ type: "helperHello", url: location.href, visible: document.visibilityState === "visible", focused: document.hasFocus() }));

  function connect() {
    try {
      ws = new WebSocket(socketURL);
    } catch {
      return setTimeout(connect, (wait = Math.min(wait * 2, 30000)));
    }
    ws.onopen = () => {
      wait = 1000;
      hello();
    };
    ws.onmessage = (e) => {
      let msg;
      try {
        msg = JSON.parse(e.data);
      } catch {
        return;
      }
      if (msg.type === "ping") ws.send(JSON.stringify({ type: "pong" }));
      if (msg.type === "inspect") {
        let result;
        try {
          result = inspect(msg);
        } catch (err) {
          result = { found: false, reason: String(err && err.message) };
        }
        ws.send(JSON.stringify({ type: "inspectResult", requestId: msg.requestId, ...result }));
      }
    };
    ws.onclose = () => setTimeout(connect, (wait = Math.min(wait * 2, 30000)));
  }

  addEventListener("focus", hello);
  document.addEventListener("visibilitychange", hello);
  addEventListener("popstate", hello);
  connect();
})();
