# Tweak

Comment on a web page and send the comments to Claude Code running on your machine. Comments resolve on their own when the agent is done.

- Design: https://claude.ai/artifact/UFmGMhCky7pFKxjb1g4G5c
- Build spec: https://claude.ai/artifact/4byo2U59xK5g4YUWbLBQio

Everything in the spec's build order is in: Edit and Ask comments, the popup with History and Settings, before/after, screenshots, Retouch and Build it.

## Try it

1. Install and start the bridge (keep the terminal open):

   ```sh
   npm install
   npm run bridge
   ```

   It needs the `claude` CLI on your PATH, signed in.

2. Load the extension: open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked** and pick the `extension/` folder. The welcome page opens: a tour of Tweak on a made-up app with a simulated agent, setup steps, and then the same app with your real agent. Reopen it from the popup's Settings (**Welcome tour and practice app**).

3. Serve an app from a git repo on localhost. To try the bundled demo:

   ```sh
   npm run demo   # http://localhost:3000
   ```

4. Open the page and press **⌥⇧C** (or click the Tweak icon, then **Comment on this page**). The toolbar shows the branch it found.

5. Press **C**, click an element (or drag a box over an area: Tweak reads what's visible on top inside it), type what should change, press **↵** and it goes to the agent. **Tab** switches between **Edit** (the agent changes your code) and **Ask** (the agent only answers). Prefer to batch? Turn off **Send right away** (in Settings, or at the bottom of the comments list): ↵ then adds a draft, and **Send** (or **⌘↵**) sends them all as one run.

Ask works on any site. Without a project, the agent runs in an empty scratch folder and can only fetch web pages. Edit needs a site served from your machine. Answers stay open on an amber pin; reply to ask a follow-up, or Resolve.

The comments button on the page toolbar (or **L**) lists every comment on the page: drafts first, resolved ones behind a switch; click one to jump to it.

The toolbar icon opens the popup: the project for this site (switch to **No project** to keep the agent away from your code on this site), open comments, resolved comments from every page, and shortcuts.

Before/after: when you add an Edit draft, Tweak takes a picture of the element. When the agent is done and the page shows the change (your dev server reloads it, or you click **Reload** in the toast), it takes the after picture. Open a finished comment to flip between **Before** and **After**, or hold **B** on the page to lay the before pictures over it.

Screenshots: press **S** (or the camera on the toolbar). Pick **Area** (drag), **Element** (hover, **↑**/**↓** for parent/child, click) or the **whole page** (scrolled and stitched; fixed headers appear once). **Frame** puts it in a browser window. It's saved to your Desktop by the bridge (to Downloads if the bridge isn't running); the card that appears can copy it or show it in Finder.

Retouch: press **R** (or **Retouch** in the screenshot bar), pick an element and say how it should look, e.g. "greet Maya, zero overdue". The agent returns page changes (no tools, no code access) and Tweak applies them to this tab only — handy before a screenshot. Undo one from its teal pin, **Reset** all from the toolbar, hold **B** to see the page without them; a reload drops them. Inserted HTML is cleaned: no scripts, event handlers or `javascript:` links.

Build it: on an answered Ask about another site, **Build it** picks one of your projects (any localhost app Tweak has seen), lets you edit the instruction, and adds an Edit draft with the reference attached (that page, the element's HTML, your question and the answer). Your app opens with the draft ready to send.

Settings (gear in the popup): agent status, save screenshots to Desktop or Downloads, browser frame on by default, resolve automatically. The Resolved tab searches every page, grouped by day and page.

Developing Tweak: while the bridge runs from this repo, it watches `extension/`. Save a file and Tweak reloads itself, and open tabs get the new version without a page reload (Tweak reopens if it was open). `npm run dev` also restarts the bridge when `bridge/` changes (this stops any agent run in progress). `TWEAK_WATCH=0 npm run bridge` turns the watching off.

Pins: orange outline = draft (amber for Ask), blue = working (hover for progress and Stop), amber = answered, red = failed (Retry), green = resolved (shown briefly, then hidden; **H** shows them).

Practice app: the bridge keeps a small shop app ("Fieldnotes", from `bridge/playground/`) in its own git repo at `~/.tweak/playground` (`TWEAK_PLAYGROUND` moves it) and serves it at http://127.0.0.1:47321/playground/. The welcome page embeds it with Tweak already open, so the first real Ask or Edit can't touch your projects. **Reset the app** puts it back.

## Tweak in Circle

[Circle](https://dobrinov.github.io/tools/circle/) comes with this extension, switched on. With the Tweak app open too, they work as one:

- The app connects Circle to Claude Code; there is no bridge to start.
- **⌥⇧C** and **⌥⇧A** are the app's, in Circle as everywhere else. What you point at gets its element, HTML and component from the page itself, on any site and without the dev helper.
- Comments made with Circle's own Tweak (the puzzle button) are listed in the app's menu and History as well. **Done** in one is done in the other.
- Pages in Circle's private mode stay out of it.

To bring Circle's copy up to date, run `cargo xtask tweak` in a Circle checkout next to this one.

## Tweak for Mac (no extension)

A menu bar app that does what the extension does, in every app, plus screenshots and GIFs. Design: https://claude.ai/artifact/5FhoBd3osLtnVmnwj6RD2x

**[Download it](https://github.com/dobrinov/tweak/releases/latest)** (macOS 14 or later), open the disk image and drag Tweak to Applications. It needs [Node.js](https://nodejs.org) 20 or later and [Claude Code](https://claude.com/claude-code), signed in. To update, download it again.

Or build it yourself:

```sh
npm install
mac/build.sh --install   # builds mac/build/Tweak.app, copies it to ~/Applications and starts it
```

It runs the bridge itself (Node and `claude` must be on your PATH). If an older `npm run bridge` is already on port 47321, stop it.

Grant **Accessibility** (to know what you point at) and **Screen Recording** (pictures) in System Settings › Privacy & Security. When you build it yourself, signed ad hoc, macOS forgets these on every rebuild. Signed with your Apple Development identity, they stay (the first build asks to use the key: Always Allow).

- **⌥⇧C** point and comment, **⌥⇧A** ask: hover to highlight, click to pick, drag for an area, **W** window, **F** whole screen, **↑/↓** parent/child, **⇥** Edit/Ask, **esc** cancel. A localhost page in the browser finds its project from the port. For any other app, pick its project folder in the comment box (remembered per app).
- **⌥⇧C** comments start on **Ask** when there's no project to edit, and switch to Edit as soon as one is found or picked. While picking, scroll (or **↑/↓**) walks up and down the element hierarchy, skipping wrappers the same size as what's highlighted.
- **⌥⇧S** screenshot (same picking), **⌥⇧R** the last area again, **⌥⇧G** record a GIF: pick an area, move or resize it, click **Record**; again to stop. Keys you press and clicks (rings, a dot while dragging) are drawn into the GIF, both switchable in Settings; 60 s max.
- **⌥⇧D** record a demo: click the app to record (a browser records only its page area, the iOS Simulator or Android emulator its window; **Add app** for a second one to hand off between browser and phone), click **Record** (or ⌥⇧D), go through the demo, then **Finish** (in the bar at the top, or ⌥⇧D again). Only the picked apps are recorded. Every click, what you type (passwords become dots), app switches, tab and page changes become steps with a screenshot of the window, plus the DOM and component from the dev helper on localhost pages. Claude rebuilds the screens (reading your code when the page is a local project), leaving out mistakes, backtracking and waiting, and using the app's real assets: SVGs copied from the code, image and font files from the project or downloaded from the running app, and anything else cut out of the screenshots, all embedded so the file stands alone, and Tweak saves one standalone HTML file next to your screenshots: **Playback** replays the steps with a cursor, captions and a timeline (space, ←/→), **Explore** lets people click around (hotspots, back, a list of all screens), with a browser window with tabs and a phone side by side when the demo moves between them. The phone can be put away (**Phone**, or M) and slides back in when something happens on it. All controls sit in one toolbar at the top and the devices are scaled to fill the rest of the window. The player is `bridge/demo/player.html`; Claude only writes the screens and the flow into it.
- **Let Claude do the demo**: after picking the app with **⌥⇧D**, type what to show instead of clicking **Record** (“create an invoice for Acme and send it”) and press **↵**. Claude goes through your real app with the mouse and keyboard while Tweak records, writes the captions, and the prototype is built when it gets there. **esc**, or **Stop** in the bar, takes the mouse back at any moment; you can then build what's there or discard it. It works in the picked apps only (no other windows, no ⌘Q or ⌘W, no opening websites besides the one you started on and those you name), reads your code when the page is a local project, and is told not to delete, pay, publish or send anything you didn't ask for. It is your real app, though: what it creates stays there. Ten minutes at most. `open "tweak://demo?show=create%20an%20invoice"` fills in the instruction; you still pick the app and start it.
- **Share a demo**: **Video** or **GIF** on the finished demo's card (or under the demo in the menu's recent captures) films the playback, with the cursor and captions, saves it next to the prototype and copies it, ready to paste into Slack, an email or a pull request. It takes a few seconds and nothing leaves your Mac. Videos are 1920 px wide MP4s; GIFs follow the size and frame rate in Settings (15 fps at most). The prototype itself is a single HTML file: put it on any web host to share the clickable version.
- **Conversations**: a pointer stays where you commented and shows what Claude is doing: an arrow while your comment is on its way, dots while it thinks, a magnifier while it reads or searches, a text cursor while it edits, a check mark when it's done, a question mark when it failed. A dot on it means there's something new. Click it to read the conversation and ask more. It follows the window and the scrolling, and hides when you're on another page or something covers it. **Done** (in the window, by right-clicking the marker, or ⌥ in the menu) takes the marker away, with **Undo** for a few seconds. The menu bar lists open conversations by what Claude answered, unread ones first, and closed ones under **History**, where they can be reopened. Sending an empty question asks “What is this?”. After Tweak restarts, markers go back to where they were in the window but no longer follow scrolling.
- Results arrive as cards in the corner; the menu bar also lists recent captures. Shortcuts, save folder and GIF settings live in Settings.
- Tweak reconnects to its bridge when that goes quiet, asks it what happened to the comments that are out, and sends again what never arrived.
- **Component and source line**: add the dev helper to your app, in development only: `<script src="http://127.0.0.1:47321/tweak.js" async></script>` (or click **Add Tweak's dev helper…** in the comment box and the agent adds it). Then a pick on that page tells the agent the element, its HTML, and the React, Vue, Svelte or Angular component and the file that renders it. Pages connect to the bridge only as helpers: they can answer what's at a spot on the screen, nothing else.
- `open tweak://comment` (also `ask`, `screenshot`, `record`, `repeat`, `demo`, `settings`; `record?area=x,y,w,h` starts from an area) for Raycast, Alfred or scripts.

To make a release: set the version (`package.json`, `bridge/server.js`), run `mac/release.sh`, which signs and notarizes the disk image, then publish that and `SHA256SUMS.txt` as a GitHub release.

Not in yet: Retouch, scrolling screenshots and GIF trimming.

## How it works

- `bridge/` — a WebSocket server on `127.0.0.1:47321` (plain HTTP on the same port serves only `/playground/`). It only accepts connections from Chrome extensions and local apps; pages on localhost may only answer as the dev helper. For a localhost URL it finds the process listening on the port, its folder, and the git worktree and branch (`bridge/project.js`). A batch of comments becomes one `claude -p` run in that worktree, with progress streamed back and a per-comment result (`bridge/agent.js`). Each run gets only the tools its mode needs (`--tools`), and no MCP servers.
- `bridge/drive.js` — a demo Claude does itself: one `claude -p` run whose only way to act is a small MCP server on the bridge's port, at an address that's secret and ends with the run. Each action goes to the Mac app (`mac/Sources/Tweak/DemoDriver.swift`), which checks it, records the step and then makes the click or keystroke.
- `bridge/files.js` — saves screenshots to the Desktop with safe, unique names; only files it saved can be revealed.
- `extension/inspect.js` — says what is at a spot on a page (element, HTML, component, source). The dev helper and the extension share it.
- `extension/` — Manifest V3. The service worker holds the bridge connection and stores comments in `chrome.storage.local`. If the bridge is down, sent comments wait as queued and go out when it is back. The content script draws everything in a closed shadow root.

## Tests

```sh
npm test
```

The bridge tests use `bridge/fake-claude.js` in place of the real CLI. Set `TWEAK_CLAUDE_BIN` to point the bridge at a different binary.
