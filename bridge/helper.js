// Tweak's dev helper, served by the bridge at /tweak.js. Add it to your app in
// development only:
//   <script src="http://127.0.0.1:47321/tweak.js" async></script>
// When you point at the page with the Tweak Mac app, the app asks this script what
// is at that spot on the screen and gets the element, its HTML, and the component
// and source file that render it (React, Vue, Svelte, Angular).
// Served together with extension/inspect.js, which does the looking.
// It can only answer those questions: the bridge gives pages no other powers.
(() => {
  if (window.__tweakHelper) return;
  window.__tweakHelper = true;

  const script = document.currentScript;
  const base = new URL(script && script.src ? script.src : "http://127.0.0.1:47321/tweak.js");
  const socketURL = `ws://${base.host}`;

  // Screen point → page point. A mouse event carries both, so the gap between them is
  // exactly where the page sits on the screen. Before the first one, estimate it.
  let offset = null;
  addEventListener("mousemove", (e) => (offset = { x: e.screenX - e.clientX, y: e.screenY - e.clientY }), { capture: true, passive: true });
  addEventListener("pointerdown", (e) => (offset = { x: e.screenX - e.clientX, y: e.screenY - e.clientY }), { capture: true, passive: true });
  const toPage = (x, y) => {
    const o = offset || { x: screenX + (outerWidth - innerWidth) / 2, y: screenY + (outerHeight - innerHeight) };
    return { x: x - o.x, y: y - o.y };
  };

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
          result = window.__tweakInspect(msg, toPage);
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
