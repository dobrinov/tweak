# Tweak

Comment on a web page and send the comments to Claude Code running on your machine. Comments resolve on their own when the agent is done.

- Design: https://claude.ai/artifact/UFmGMhCky7pFKxjb1g4G5c
- Build spec: https://claude.ai/artifact/4byo2U59xK5g4YUWbLBQio

This is the first slice: Edit comments on sites served from your machine. Ask mode, the popup, before/after, screenshots and Retouch come next (see the build order in the spec).

## Try it

1. Install and start the bridge (keep the terminal open):

   ```sh
   npm install
   npm run bridge
   ```

   It needs the `claude` CLI on your PATH, signed in.

2. Load the extension: open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked** and pick the `extension/` folder.

3. Serve an app from a git repo on localhost. To try the bundled demo:

   ```sh
   npm run demo   # http://localhost:3000
   ```

4. Open the page and press **⌥⇧C** (or click the Tweak icon). The toolbar shows the branch it found.

5. Press **C**, click an element, type what should change, press **↵** to add it as a draft. Add as many as you like, then click **Send** (or **⌘↵**).

Pins: orange outline = draft, blue = working (hover for progress and Stop), red = failed (Retry), green = resolved (shown briefly, then hidden; **H** shows them).

## How it works

- `bridge/` — a WebSocket server on `127.0.0.1:47321`. It only accepts connections from Chrome extensions. For a localhost URL it finds the process listening on the port, its folder, and the git worktree and branch (`bridge/project.js`). A batch of comments becomes one `claude -p` run in that worktree, with progress streamed back and a per-comment result (`bridge/agent.js`).
- `extension/` — Manifest V3. The service worker holds the bridge connection and stores comments in `chrome.storage.local`. If the bridge is down, sent comments wait as queued and go out when it is back. The content script draws everything in a closed shadow root.

## Tests

```sh
npm test
```

The bridge tests use `bridge/fake-claude.js` in place of the real CLI. Set `TWEAK_CLAUDE_BIN` to point the bridge at a different binary.
