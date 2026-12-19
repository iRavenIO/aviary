# Plan: the agent browser (stage G)

Owner's request (19 December 2026): keep the browser simple. One Chromium in the run's VM,
shown in a tab of the run, driven by the agent over the Chrome DevTools Protocol (CDP). The
person and the agent use the same browser and see the same pages. Many tabs from the start.
No sound in this version. No browser toolbar is required, but tabs must be managed.

Status: approved by the owner on 19 December 2026 ("Are movafegham"), with one addition of
his: cookie values and typed passwords must never enter the VM. The VM gets placeholders and
the gateway on the Mac puts the real values back in requests (section 7). Order: after group
S (`docs/plans/remaining-tasks.md`).

This plan replaces the outline in `docs/plans/next-version-plan.md`, section 11. It keeps the
aim of ADR 0009 (no session cookie in the VM) with placeholders in place of a hidden jar.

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
| Browser tab | App | Tab strip, address field, frame view, input, dialogs, Take control. Secret typing (section 7.2). |
| Secret store and swap | Gateway on the Mac | Holds real cookie values and typed secrets per run. Gives the VM placeholders; puts the real values back in requests to the site they belong to (section 7). |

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

## 7. Sign-ins: cookies and passwords stay on the Mac

Rule: a real cookie value or a typed secret never enters the VM. The VM holds placeholders.
The gateway already sees the browser's traffic in clear (the run's CA, as for the agent's
own credentials); it swaps placeholders for real values on the way out and real values for
placeholders on the way in.

A placeholder is `avs_` and 32 random letters and digits (no characters that URL, JSON or
form encoding would change). Each placeholder is bound to one site: the registrable domain
(eTLD+1) where it was made. The gateway puts the real value back only in requests to that
site. A placeholder sent anywhere else goes out unchanged, so the real value cannot be
carried to another site by the agent or by a page.

### 7.1 Cookies

- Response: for every `Set-Cookie`, the gateway stores the real value under the run and the
  site, and passes the cookie on with a placeholder value. Name, path, expiry and flags stay,
  so Chromium keeps and sends the cookie as usual.
- Request: in `Cookie` headers to the bound site, the gateway swaps placeholders for real
  values. It also swaps placeholders found in other headers and in the body, for sites whose
  page script copies a cookie into a header (CSRF tokens).
- WebSocket upgrades are requests like the others.
- Page script that reads `document.cookie` sees placeholders. This breaks only a site that
  computes something from a cookie's value in the page; the spike lists such cases.
- Not covered: tokens a site returns in a response body and keeps in `localStorage`. They
  stay in the VM. Recorded as a known limit.
- Cookies live as long as the run. Keeping sign-ins between runs (the scopes of ADR 0009) is
  a later step on top of the same store.

### 7.2 Passwords and other secret fields

The person types in the app, not in the VM, so the app decides what reaches the VM.

- Before it sends keys, the app asks the proxy what the focused field is. For
  `type=password`, and for `autocomplete` values `current-password`, `new-password`,
  `one-time-code`, `cc-number`, `cc-csc`, the app switches to secret typing.
- Secret typing: the field gets a lock badge in the app. Keys are kept on the Mac. When the
  person leaves the field or presses Return, the app makes a placeholder, gives the real value
  to the gateway bound to the site in the address field, and types only the placeholder into
  the page.
- The person can also turn secret typing on by hand for any field (a lock button by the
  address field), for fields the page does not mark.
- Scope (owner, 19 December 2026): this protects the person's secrets from the agent. It is
  not a defence against phishing or a hostile site; such sites are out of scope.
- The lock sheet names the site the secret is bound to in large type ("Password for
  github.com"), so a look-alike host the agent set up is easy to see.

### 7.3 Pages made in the VM (owner, 19 December 2026)

The agent can build a page that looks like a real site. The person must always see when a
page comes from inside the VM.

- A page is "made in the VM" when the top-level address is `localhost`, `127.0.0.0/8`,
  `::1`, `0.0.0.0`, the VM's own addresses, a `*.localhost` name, `file:`, or a `data:` or
  `blob:` address opened from such a page. A frame inside a page counts the same way for the
  field the person types in.
- Such a page gets an orange frame around the whole view and a label "Made in this VM" in the
  address field. The colours of real sites never use that frame.
- Secret typing on such a page shows "This page is made in the VM. Your secret will not
  leave the Mac." and binds the placeholder to no site, so the gateway never swaps it. The
  agent's page gets only the placeholder.
- The address and frame list come from the VM and are not proof. This mark is a help for the
  person, in the scope above, not a security boundary; the boundary is the binding of secrets
  to a site in the gateway.
- The agent never sees the value. Its guide tells it to ask the person to sign in and wait.
- In the trace, secret typing shows as "secret typed" with the site, never a value.
- Known limits: a site that hashes or encrypts the password in the page before sending it
  (for example SRP sign-in) gets the placeholder hashed and the sign-in fails; a site that
  checks password rules in the page sees the placeholder's length and characters. For these
  the person turns secret typing off for that field and the value goes into the VM, after a
  warning.

## 8. Not in this version

- Sound. Possible later: a virtual sound card in the VM, Opus over the guest channel.
- Keeping sign-ins between runs (the scopes of ADR 0009).
- Filling saved passwords for the person (from Keychain); the swap of section 7.2 is the
  base for it.
- Tokens kept in `localStorage`.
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

## 9b. Spike SG-2 (with SG-1)

1. The gateway sees Chromium's HTTPS in clear with the run's CA, HTTP/2 included.
2. A hand-made swap (cookie values and one typed password replaced by placeholders) on two
   real sites with a test account: sign-in works, a page reload stays signed in, a CSRF
   form posts.
3. A placeholder sent to a third site arrives unchanged.
4. Note every site behaviour that breaks.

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
| G9 | Gateway: secret store per run and site, cookie swap both ways, placeholder swap in requests bound to the site | boundary |
| G10 | App and proxy: secret typing (detection, lock badge, manual lock, hand-off to the gateway) and the "Made in this VM" mark (7.3) | boundary |
| G11 | Integration scenario `g-browser` in a VM: SG-1 steps 3 to 5, many tabs, a dialog, a download, the lock, a sign-in with no real cookie or password found anywhere in the VM | builder |

Review: an independent review of G2 and G8 (the lock and the input path) and of G9 and G10
(the secret swap) before their commits, and of the whole stage at its end, as the working
method of 18 December 2026 says. Negative tests for G9: a placeholder to another site, a
look-alike domain, a placeholder in a redirect to another site, a cookie set for a parent
domain.

## 11. Owner's test (to add to `docs/owner-test-plan.md` when built)

1. Start a run, open the Browser tab. Expected: `https://iraven.io` shows.
2. Ask the agent to open two sites in two tabs and read a heading from each. Expected: both
   tabs in the strip, the agent's mark moves, the view follows.
3. Take control, sign in to a site by hand, release. Expected: the agent's clicks waited and
   the agent now works signed in.
4. Open a page with `alert`, a download link and a file upload. Expected: the sheets show and
   both of you can answer.
5. Open the trace. Expected: one `browser` event per step; the sign-in shows "secret typed",
   no value.
6. Ask the agent to serve a page with a password field on `localhost` and open it. Expected:
   orange frame, "Made in this VM", and the lock sheet says the secret will not leave the Mac.
7. In the run's terminal, search the browser profile for your password and a cookie value
   copied from the site. Expected: neither is found; only `avs_` placeholders.
