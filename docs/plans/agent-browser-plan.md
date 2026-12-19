# Plan: the agent browser (stage G)

Owner's request (19 December 2026): keep the browser simple. One Chromium in the run's VM,
shown in a tab of the run, driven by the agent over the Chrome DevTools Protocol (CDP). The
person and the agent use the same browser and see the same pages. Many tabs from the start.
No sound in this version. No browser toolbar is required, but tabs must be managed.

Status: written 19 December 2026, waiting for the owner's approval before any task. Order:
after group S (`docs/plans/remaining-tasks.md`).

This plan replaces the outline in `docs/plans/next-version-plan.md`, section 11. The gateway
cookie jar of ADR 0009 is set aside for this version (section 8).

## 1. What the person and the agent get

- Each run has one Chromium, started the first time the agent or the person uses it.
- The run page has a Browser tab: a strip of browser tabs, a small address field with Back,
  Forward and Reload, and the page itself. The person clicks, types, scrolls and pastes in it.
- The agent drives the same Chromium with the `chrome-devtools-mcp` server. It can open,
  switch and close tabs, navigate, click, type, read the page, take screenshots, read the
  console and the network list.
- A mark on the tab strip shows which tab the agent works in. The view follows the agent
  until the person picks another tab or takes control.
- Take control: while the person holds control, the agent's input commands wait. Release
  hands control back. Reading commands (snapshot, screenshot, console) never wait.
- Every agent command and every person action is written to the trace as a `browser` event.

## 2. Why both see the same thing

There is one Chromium process per run and one profile. The app and the agent never get
copies: both are CDP clients of the same browser, through one proxy in the VM (section 3).
Each tab is a CDP target with one id; the app shows the frames of that target, and the
agent's commands go to that target. The proxy knows which target each agent command goes to,
so the app can show where the agent is.

## 3. Parts

| Part | Where | What it does |
| --- | --- | --- |
| Chromium | VM, agent's user | `--headless=new`, own profile under the run's home, `--remote-debugging-port` on 127.0.0.1 only, `--disable-quic`, traffic through the run's proxy with the run's CA. Opens `https://iraven.io` first. |
| `aviary-browser` proxy | VM | The only CDP endpoint the agent sees. Forwards all CDP traffic. Tracks targets, the agent's current target, and the control lock. Writes `browser` events. Serves the app's stream over the guest channel. |
| `chrome-devtools-mcp` | VM, pinned version in the image | Started by the agent's MCP config with `--browserUrl` set to the proxy. No download at run time. |
| Guest channel messages | VM to Mac | Tab list, frames of the viewed tab, dialogs, downloads; and back: input, tab actions, dialog answers, control lock. |
| Browser tab | App | Tab strip, address field, frame view, input, dialogs, Take control. |

Chromium listens only inside the VM. Nothing on the Mac opens a CDP port.

## 4. Tabs

- The proxy keeps the list of page targets with title, address and loading state, from
  `Target.targetCreated`, `Target.targetInfoChanged` and `Target.targetDestroyed`.
- New tab from the person (`+` in the strip) or from the agent (`new_page`), and tabs opened
  by a page (`target=_blank`, `window.open`, sign-in popups) all appear in the strip.
- A tab a page opens becomes the viewed tab. When it closes, the view goes back to the tab
  that opened it. Sign-in popups therefore work without special handling.
- Closing the last tab opens a blank one; Chromium keeps running until the run stops.
- Limit: 20 tabs per run. Past it, the oldest tab the agent is not in is closed and the trace
  says so.

## 5. Showing the page

- `Page.startScreencast` on the viewed tab only, JPEG, sized to the view, frames acknowledged
  so a slow link drops frames instead of queueing them.
- Input: `Input.dispatchMouseEvent`, `Input.dispatchKeyEvent`, `Input.insertText` (also for
  input methods), mouse wheel for scrolling.
- Paste: Command-V sends the Mac clipboard text with `Input.insertText`. Copy: Command-C
  reads the page selection and puts it on the Mac clipboard.
- Animations and video show at the screencast's frame rate. There is no sound (section 8).

## 6. Dialogs and other browser UI

| Case | What happens |
| --- | --- |
| `alert`, `confirm`, `prompt`, leave-page | A sheet over the tab with the page's text. The person or the agent answers; the first answer counts (`Page.handleJavaScriptDialog`). |
| File upload | `Page.setInterceptFileChooserDialog`. The person picks a file from the run's project folder or Downloads; the agent uses its own upload tool. |
| Download | Saved to `~/Downloads` in the VM (`Browser.setDownloadBehavior`). The tab lists them with name, size and state. A "Move to project folder" button puts a file in the project folder mounted in the VM, if the person wants it there. Nothing is copied to the Mac by any other way. |
| HTTP Basic sign-in | `Fetch.authRequired`. A sheet for name and password that only the person fills. |
| Camera, microphone, location, notifications, clipboard read | Denied (`Browser.setPermission`). |
| New site | The network rule of stage C applies: a site not yet allowed raises the access dialog. |

## 7. Sign-ins and data

- The person signs in by hand in the tab. Cookies and site data stay in the run's profile and
  go away with the run.
- Passwords are typed by the person. The agent is told in its guide to ask the person to
  sign in and to wait.
- A typed value in a password field is masked in the trace.

## 8. Not in this version

- Sound. Possible later: a virtual sound card in the VM, Opus over the guest channel.
- Keeping sign-ins between runs, and the gateway cookie jar of ADR 0009.
- Filling passwords for the person.
- A CLI for the browser.
- GPU acceleration. Rendering is in software, so WebGL and heavy video are slow.

## 9. Spike SG-1 (before any task)

In a VM from the current image, by hand and with notes in this section:

1. Chromium package for the image's distribution and architecture: size, start time, memory
   with five tabs.
2. Headless screencast: frame rate at the default view size; a page with a CSS animation and
   an MP4 (H.264) and a WebM video. Note which codecs play.
3. `chrome-devtools-mcp --browserUrl` through a plain forwarder: the agent opens a page, the
   screencast shows it, a click from the screencast side is seen in the agent's snapshot, and
   both report the same target id.
4. A sign-in popup (for example "Sign in with GitHub" on a test site) completes and returns
   to the first tab.
5. Traffic goes through the run's proxy, the run's CA is trusted, and a new site raises the
   stage C dialog.

If a step fails, record why and change the plan before building.

## 10. Tasks

| Task | Area | Kind |
| --- | --- | --- |
| G1 | Image: Chromium, Node, pinned `chrome-devtools-mcp`, launch on first use, stop with the run | builder |
| G2 | Guest proxy: forward CDP, track targets and the agent's target, control lock | boundary |
| G3 | Trace contract: the `browser` event; emitted by the proxy, password values masked | builder |
| G4 | Guest channel messages and the daemon and XPC relay | builder |
| G5 | Agent MCP config for Claude Code and Codex, and the guide text | builder (text by a smaller model) |
| G6 | App: Browser tab with tab strip, address field, frame view, input, copy and paste | builder |
| G7 | App and proxy: dialogs, file chooser, downloads, HTTP Basic, permissions | builder |
| G8 | Take control and follow-the-agent in the app | builder |
| G9 | Integration scenario `g-browser` in a VM: steps 3 to 5 of the spike, many tabs, a dialog, a download, the lock | builder |

Review: one independent review of G2 and G8 (the lock and the input path), and of the whole
stage at its end, as the working method of 18 December 2026 says.

## 11. Owner's test (to add to `docs/owner-test-plan.md` when built)

1. Start a run, open the Browser tab. Expected: `https://iraven.io` shows.
2. Ask the agent to open two sites in two tabs and read a heading from each. Expected: both
   tabs in the strip, the agent's mark moves, the view follows.
3. Take control, sign in to a site by hand, release. Expected: the agent's clicks waited and
   the agent now works signed in.
4. Open a page with `alert`, a download link and a file upload. Expected: the sheets show and
   both of you can answer.
5. Open the trace. Expected: one `browser` event per step, with the password masked.
