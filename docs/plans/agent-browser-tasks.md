# Tasks: the agent browser (stage G)

Design: `docs/plans/agent-browser-plan.md` (approved by the owner on 19 December 2026). This
file cuts it into tasks a builder can do without searching. Every `path:line` was mapped on
19 December 2026 at commit `9cac287`; a builder checks the lines before editing, since other
work may have moved them.

## 0. Runbook for the managing session (start here after "continue")

1. Read `.claude/rules/project.md` (working method of 18 December 2026), section 14 of
   `docs/HANDOVER.md`, this file, and the plan. Ledger: `~/.claude/ledgers/aviary/g.md`.
2. Check the usage ("Weekly, all models"; mark 70% unless the owner names another) and free
   disk (`df -h /`; a base image build needs the image's size plus 5 GB, ADR 0007). Record
   both in the ledger.
3. Run the spikes SG-1 and SG-2 yourself (section 2). They decide the four open values of
   section 1 (marked SG). Write the results into section 2 of this file and the plan.
4. Build the waves of section 3 in order. Inside a wave, tasks own different files and may
   run one after the other on the same Sonnet builder (working method), or in parallel when
   their files do not overlap. `builder-boundary` (Opus, medium) for tasks marked boundary.
5. After each task: read its log with Haiku, run nothing again unless the log is unclear,
   update the ledger row, commit and push the task (`BR<n>: <what>`), no tag.
6. After the last task: one Opus review of the whole stage (section 5), fixes by the same
   builder, an Opus check of the fixes only. Then: build and install the app on this Mac,
   screenshots of every changed screen, report to the owner in Farsi, then the full gate
   (`scripts/test-wrap.sh make m4-gate` plus `make test-xcode` and the `g-browser` scenario).
7. Add the owner's test to `docs/owner-test-plan.md` (plan section 11), write amendment C94
   (section 4) and update `docs/trace-contract.md`. Update `docs/HANDOVER.md` section 14.
8. Stop and ask only for what `.claude/rules/project.md` lists (real credentials, sudo,
   anything outward-facing). The two real sites of SG-2 need a test account: look in Vault
   first (`vault kv list`); if none, use two public sites that need no account for the cookie
   part and record the sign-in part as not exercised.

## 1. Rulings (decided; a builder does not reopen them)

| # | Ruling |
| --- | --- |
| R1 | New vsock port `PortBrowser = 1016` (guest `guest/linux/internal/proto/limits.go:12-35`, host `shared/AviaryKit/Sources/AviaryKit/Guest/GuestPorts.swift:6-27`). Guest protocol 12 becomes 13 (`limits.go:66`, `ControlMessage.swift:56`). XPC `ProtocolVersion.current` 45 becomes 46 (`shared/AviaryKit/Sources/AviaryKit/XPC/ProtocolVersion.swift:10`). A host or guest that is older refuses the browser with one clear line, as containers do (`GuestChannels.swift:1311-1316`). |
| R2 | Chromium runs as a separate user `browser` (uid 1001, primary group `browser`, also in group `agent`), never as `agent`, so the agent cannot attach to it. It is started by `aviary-guest` (root) with `--remote-debugging-pipe`; it opens no TCP debugging port. Flags: `--headless=new --remote-debugging-pipe --user-data-dir=/var/lib/aviary-browser/profile --disable-quic --no-first-run --no-default-browser-check --password-store=basic --disable-background-networking --disable-sync --metrics-recording-only --hide-scrollbars --window-size=1280,800 --disable-component-update`. The sandbox stays on (R22). |
| R3 | The proxy lives in `aviary-guest` (new package `guest/linux/internal/browser/`). The agent's only endpoint is `http://127.0.0.1:9222` (`/json/version`, `/json/list`, and the WebSocket `/devtools/browser/aviary`). The app reaches the proxy over `PortBrowser`. |
| R4 | Chromium starts on the first connection to 9222 or the first `browserWatch` from the host; it stops with the run. On start it opens `https://iraven.io`. |
| R5 | Chromium build (SG): the Playwright Chromium build for linux-arm64, pinned by URL and SHA-256 in `imagebuilder/internal/seed/pins.go` like Node (`pins.go:12-17`). The Ubuntu package is a snap and is not used. SG-1 records the exact version, URL, size and SHA-256. |
| R6 | `chrome-devtools-mcp` (SG): an npm tarball pinned by version and SHA-256 in `pins.go`, installed globally with the image's Node at build time. SG-1 records the version. It is started by the agent's MCP config as `chrome-devtools-mcp --browserUrl http://127.0.0.1:9222`. |
| R7 | The run CA: Chromium on Linux reads the NSS database, not the system bundle. The image installs `libnss3-tools` and creates the empty database `/var/lib/aviary-browser/.pki/nssdb` (`certutil -N --empty-password`, owner `browser`) before Chromium ever starts; at configure time the guest adds the run CA (subject `Aviary Run <run id>`, from the system bundle) with `certutil -A -t C,, -n aviary-run`, replacing an older one. (SG-1 confirms that the run CA reaches the guest and where its file is; `guest/linux/internal/run/claudestate.go:18` names the system bundle the agent uses.) |
| R8 | Frames on `PortBrowser` use the same length-prefixed framing as the control port (`guest/linux/internal/proto/control.go:768-785`), with JSON headers and a binary body for JPEG. Guest to host: `browserTabs`, `browserFrame`, `browserFocus`, `browserDialog`, `browserDownloads`, `browserEvent`. Host to guest: `browserWatch`, `browserInput`, `browserAction`, `browserDialogAnswer`, `browserLock`, `browserProfile`. Field lists are in BR4. |
| R9 | Screencast: `Page.startScreencast` on the watched target only, `format: jpeg`, `quality: 60`, `maxWidth/maxHeight` from `browserWatch`, every frame acknowledged with `Page.screencastFrameAck` only after the host has taken it, so a slow link drops frames instead of queueing. |
| R10 | Control lock: while the person holds the lock, the proxy holds these agent commands until release: every `Input.*`, `Page.navigate`, `Page.reload`, `Page.navigateToHistoryEntry`, `Target.createTarget`, `Target.closeTarget`, `Target.activateTarget`, `DOM.setFileInputFiles`, `Page.handleJavaScriptDialog`, `Runtime.evaluate` and `Runtime.callFunctionOn` with `userGesture: true`. A held command fails after 120 s with the CDP error `{"code":-32000,"message":"The person holds the browser. Try again later."}`. Everything else passes. |
| R11 | Trace: a new host event kind `browser` (`shared/AviaryKit/Sources/AviaryKit/Models/Event.swift:47-52`, Go `gateway/internal/wire/event.go:11-17`, lane `apps/Aviary/Core/Sources/TraceLanes.swift:5-14`). Attributes: `actor` (`agent` or `person`), `method`, `target`, `url` (top-level), `detail`. Values of `Input.insertText` and `DOM.setFileInputFiles` are never recorded; secret typing records `secret typed` and the site only. |
| R12 | Site = the registrable domain (eTLD+1) from `golang.org/x/net/publicsuffix` (already in `gateway/go.mod` through `golang.org/x/net v0.62.0`), computed in the gateway only. Hosts that are IP addresses are their own site. |
| R13 | Cookie placeholder: `avs_` plus 32 characters from `[A-Za-z0-9]`. Password fake: same length and kinds as the real value; lower-case for lower-case, upper-case for upper-case, digit for digit, one of `-_.~` for every other character. Fakes and placeholders are per scope (not per run), so a copied profile keeps working. |
| R14 | A request that carries an `avs_` cookie placeholder to another site is refused and traced, the same way the injector refuses a credential placeholder today (`gateway/internal/inject/mask.go:18-48`, `exchange.go:131-137`). A password fake sent to another site goes out unchanged (it is only a random string there). |
| R15 | Password swap in bodies: only for requests to the bound site; body read up to 1 MiB (larger bodies pass unchanged and are traced); the real value is encoded for the body: percent-encoded for `application/x-www-form-urlencoded`, JSON-string-escaped for `application/json`, raw for `multipart/form-data` and `text/plain`; `Content-Length` is set again; `Transfer-Encoding: chunked` bodies are re-sent with a length. |
| R16 | Real values on the Mac: passwords in Keychain items `com.iraven.aviary.browser.secret.<scope>.<site>.<n>` (label `Aviary browser: <site> <user>`); cookie values in `<data root>/browser/<scope>/cookies.json.enc`, AES-GCM with a 256-bit key in the Keychain item `com.iraven.aviary.browser.key`. Scope ids: `run-<run id>`, `project-<sha256 of the project path, first 16 hex>`, `all`. |
| R17 | Profile save and restore: on run stop the guest packs `/var/lib/aviary-browser/profile` without `Cache`, `Code Cache`, `GPUCache`, `Service Worker/CacheStorage` as a tar over the bulk port (`GuestChannels.swift:906-925`); the daemon keeps it at `<data root>/browser/<scope>/profile.tar`. On start it is sent back before Chromium starts. The last run to stop wins. |
| R18 | "Made in the VM": top-level host `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, `0.0.0.0`, the guest's own addresses, or scheme `file:`, or `data:`/`blob:` opened from such a page. Computed in the app from `browserTabs`. Secrets typed there get a fake bound to no site; nothing goes to Keychain. |
| R19 | Downloads: `Browser.setDownloadBehavior` with `behavior: allowAndName`, `downloadPath: /home/agent/Downloads` (mode 2775, group `agent`, made by the guest). "Move to project folder" moves the file into the run's project folder in the VM, as the agent user. |
| R20 | Permissions denied for every origin: `geolocation`, `notifications`, `videoCapture`, `audioCapture`, `clipboardReadWrite`, `midiSysex` (`Browser.setPermission`, setting `denied`). |
| R21 | Limit 20 page targets per run (plan section 4). |
| R22 | (SG-1) The image installs `/etc/apparmor.d/aviary-chrome`: `abi <abi/4.0>, include <tunables/global> profile aviary-chrome /opt/aviary-browser/chromium/chrome flags=(unconfined) { userns, }`, loaded at boot. Without it Chromium stops ("No usable sandbox!") because Ubuntu 24.04 restricts user namespaces. Chromium lives in `/opt/aviary-browser/chromium/`. |
| R23 | (SG-1) The image installs `/etc/opt/chrome_for_testing/policies/managed/aviary.json` with `{"EncryptedClientHelloEnabled": false}` (root-owned, 0644). The gateway refuses ECH hellos; the feature flag does not turn GREASE ECH off in Chromium 161. |

## 2. Spikes (manager, in a VM; write results here)

### SG-1: Chromium, screencast, MCP

Done in a throw-away run with the current image (`aviary run` on a scratch project), root by
the stage R request. Nothing committed.

1. Download the Playwright Chromium linux-arm64 build (`https://playwright.azureedge.net/...`;
   find the current URL from Playwright's `browsers.json` of the latest release) and
   `chrome-devtools-mcp` (`npm pack chrome-devtools-mcp@latest`). Record version, URL, size,
   SHA-256 in R5 and R6. These two downloads are named here, so the standing go-ahead covers
   them.
2. Start Chromium with the flags of R2 as a second user, note start time and memory with five
   tabs, and run the apt list it needs (missing libraries).
3. Screencast: a 30-line Go or Node script on the pipe: frame rate at 1280x800 for a CSS
   animation page, an MP4 (H.264) and a WebM video; which codecs play.
4. A plain forwarder from 127.0.0.1:9222 to the pipe; `chrome-devtools-mcp --browserUrl` from
   Claude Code in the run: open a page, take a snapshot, click; the screencast script sees the
   same target id.
5. The run CA: where its PEM is in the guest; `certutil` into the NSS db; an HTTPS page loads
   through the gateway; a new host raises the stage C dialog.
6. A sign-in popup (`window.open` from a test page) and `Target.targetCreated` with
   `openerId`.

Result (19 December 2026, step 1):
- R5: Playwright 1.66.1 now takes linux-arm64 Chromium from Chrome for Testing. Pin: Chrome for
  Testing 161.0.8219.4, `https://storage.googleapis.com/chrome-for-testing-public/161.0.8219.4/linux-arm64/chrome-linux-arm64.zip`,
  210960393 bytes, SHA-256 `bf01cb7c4e50570e919d53017cd5f546c65879fe7c68ff84698ef836b2944174`
  (MD5 matches Google's `x-goog-hash`). Binary: `chrome-linux-arm64/chrome`.
- R6: `chrome-devtools-mcp` 1.17.0, `https://registry.npmjs.org/chrome-devtools-mcp/-/chrome-devtools-mcp-1.17.0.tgz`,
  SHA-256 `c1d739dbc1b3345bde4085cce6d91ed4de4c77cc080d0201967eed941bd9a003` (npm sha512
  integrity matches). No runtime dependencies (bundled); engines `node ^22.12.0`, so the
  image's Node 22.23.5 fits. Unpacked 11 MB.

Result (19 December 2026, steps 2 to 6; scenario `sg1-browser`, runs 1 to 5, logs
`.build/sg1-run*.log`; run 5 passed in 126 s):
- Start: Chromium answers on the pipe in about 105 ms. Memory: 953 MB of RSS with no tab,
  2.5 GB with five real sites (VM has 5.9 GB). Image growth: 417 MB unpacked plus 259 MB of
  libraries (`libnss3 libnspr4 libatk1.0-0t64 libatk-bridge2.0-0t64 libcups2t64 libxkbcommon0
  libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1 libpango-1.0-0 libcairo2 libasound2t64
  libdrm2 libx11-xcb1 libxcb1 libxext6 libdbus-1-3 libexpat1 libglib2.0-0t64 libatspi2.0-0t64
  fonts-liberation fonts-noto-color-emoji`, plus `unzip libnss3-tools` at build).
- Sandbox: Ubuntu 24.04 sets `kernel.apparmor_restrict_unprivileged_userns = 1`; Chromium
  stops with "No usable sandbox!". An AppArmor profile for the binary with `userns,` fixes it,
  the sandbox stays on (ruling R22). `--no-sandbox` is not used.
- ECH: the gateway refuses every Chromium hello ("ClientHello is encrypted (ECH or ESNI)",
  `gateway/internal/sniff/sniff.go:235-239`), since Chromium sends GREASE ECH. The flag
  `--disable-features=EncryptedClientHello` does not stop it in 161; the managed policy
  `EncryptedClientHelloEnabled: false` in `/etc/opt/chrome_for_testing/policies/managed/` does
  (ruling R23). The gateway rule stays.
- Run CA: the guest has it in the system bundle, subject `CN = Aviary Run <run id>`
  (`/etc/ssl/certs/ca-certificates.crt`); `certutil -A -t C,,` into
  `/var/lib/aviary-browser/.pki/nssdb` makes HTTPS pages load. Without it: ERR_CERT_AUTHORITY_INVALID.
  The NSS database must exist before Chromium's first start: run 4 hung in `certutil -N` after
  Chromium had touched the empty folder (R7 amended).
- Screencast: 60 fps at 1280x800, JPEG q60, about 6 KB a frame for a CSS animation.
- Codecs: H.264, VP8, VP9, AV1, AAC, MP3, Opus play; HEVC does not.
- Pop-up: `window.open` with a user gesture gives `Target.targetCreated` with `openerId` equal
  to the opener tab.
- MCP: chrome-devtools-mcp 1.17.0 with `--browserUrl http://127.0.0.1:9222` navigates, takes
  a snapshot and clicks. Every page tool needs `pageId` (from `list_pages`); BR5's guide says so.
  `/json/list` shows the same target id. Exercised against `--remote-debugging-port` in the
  spike, not through the proxy (that is BR2).
- Chromium calls Google update hosts (`update.googleapis.com`, `redirector.gvt1.com`) when
  started without R2's flags; R2 adds `--disable-component-update`.
- Not exercised: the stage C dialog for a new host (the spike ran in Open mode); BR12 covers it.

### SG-2: the swap in the gateway

1. Find whether the gateway terminates TLS for every host or only for hosts with an injection
   rule (`gateway/internal/inject/`, `gateway/internal/proxy/`). If only rule hosts, BR9 adds
   "terminate every HTTPS host for runs with the browser on". Record here.
2. A hand-made test in the injector's test harness (`gateway/internal/inject/harness_test.go`):
   a `Set-Cookie` rewritten to a placeholder, the placeholder swapped back on the next
   request, an `avs_` placeholder to another site refused.
3. With a test account from Vault (if any) on two real sites: sign in through the browser with
   the hand-made swap; reload stays signed in; a form with a CSRF token posts. Without an
   account: the cookie part on two public sites, the sign-in part recorded as not exercised.

Result (19 December 2026, step 1): the gateway terminates TLS for every HTTPS host that
passes the SNI checks (`gateway/internal/proxy/stream.go:91-92`, `serveTLS`); only hosts on the
bypass list, port 443, are spliced raw (`stream.go:86-90`, `bypass.go:197`). BR9 needs no
"terminate every host" switch. Hooks for the swap: request headers `inject/exchange.go:120-127`,
body guard `:137`, response headers and body `:247-249` (`m.header`, `newMaskReader`). The
client side may speak HTTP/2 (`tlsmint.go:36`, `stream.go:305-306`); upstream is HTTP/1.1 only
(`inject/exchange.go:311`), so the swap sees HTTP/1.1 requests upstream. Limit found: cookies of
a bypass host reach the VM in clear; BR9 traces a browser request to a bypass host and the
Browser tab shows no Protected toggle for it.

Steps 2 and 3 (19 December 2026): Vault has no test account for a website (`kv/` holds only
real GitHub accounts, which need the owner's OK). Step 2 is folded into BR9's tests (a
`Set-Cookie` rewritten to a placeholder, swapped back, an `avs_` placeholder to another site
refused), so the swap is written once. Step 3: the cookie part on public sites goes into the
BR12 scenario; a real sign-in, reload and CSRF post are not exercised and go to the owner's test
plan.

## 3. Waves and tasks

Every task: builders follow `docs/plans/builder-rules.md`; every build and test under
`scripts/timed.sh`; reading through `scripts/haiku.sh`. Go is
`GO=$PWD/.build/go1.27.1/bin/go GOTOOLCHAIN=local` (HANDOVER, W state). Swift package tests:
`scripts/timed.sh 10 .build/BR<n>-test.log swift test --filter <TestTarget>`. Lint:
`make lint`.

Wave 1: BR1a, BR1b, BR3, BR9. Wave 2: BR2, BR4. Wave 3: BR5, BR6, BR7, BR8. Wave 4: BR10, BR11. Wave 5: BR12.

### BR1a: image seed (builder)

Package `imagebuilder` (Go) only.
- `imagebuilder/internal/seed/pins.go:12-40`: add `Chromium` (version `161.0.8219.4`, URL,
  SHA-256 and size of R5, section 2 "Result ... step 1") and `ChromeDevtoolsMCP` (`1.17.0`,
  URL, SHA-256 of R6) next to Node, and carry them into the template data like `Node`
  (`pins.go:71-79`).
- `imagebuilder/internal/seed/render.go:45-46`: a constant `BrowserInstallScript =
  "/usr/local/libexec/aviary-install-browser"` next to `NodeInstallScript`.
- `imagebuilder/templates/base-user-data.tmpl`:
  - apt line `:249`: add the libraries of section 2 (SG-1 result, run 5) and `libnss3-tools`
    (`unzip` is already there).
  - `write_files` (after `:71-75`, the Node script entry): an entry for
    `BrowserInstallScript` (root, 0755) from a new `{{define "install-browser"}}` written like
    `install-node` (`:127-...`): download the Chromium zip, check SHA-256 before unpacking,
    unzip into `/opt/aviary-browser/` and rename `chrome-linux-arm64` to `chromium`, so the
    binary is `/opt/aviary-browser/chromium/chrome`; download the MCP tarball, check its
    SHA-256, `npm install -g` the local file; create user `browser` (uid 1001, own group, also
    in group `agent`, home `/var/lib/aviary-browser`, shell `/usr/sbin/nologin`); create
    `/var/lib/aviary-browser` (owner `browser`, mode 0700) and the empty NSS database
    `/var/lib/aviary-browser/.pki/nssdb` as user `browser` (`certutil -N --empty-password`) (R7).
  - `write_files`: `/etc/apparmor.d/aviary-chrome` (R22, path `/opt/aviary-browser/chromium/chrome`)
    and `/etc/opt/chrome_for_testing/policies/managed/aviary.json` (R23), both root, 0644.
- Tests: `pins_test.go` (new pins have a URL on the expected host, a 64-hex SHA-256, arm64 in
  the URL); `render_test.go` next to `TestNodeInstallScript` (`:679`): the browser script
  exists with 0755, checks the SHA-256 before `unzip` and before `npm install`, makes user
  `browser` with uid 1001, mode 0700, the NSS database; the AppArmor profile has `userns,` and
  the right path; the policy has `"EncryptedClientHelloEnabled": false`; the strings
  `--remote-debugging-port` and `--no-sandbox` appear nowhere in the rendered user data.
  Add the new files to the list at `render_test.go:776` if that test lists all files.
- Acceptance: `cd imagebuilder && ../scripts/timed.sh 10 ../.build/BR1a-test.log $GO test ./...`
  exits 0; `make lint-go` clean.

### BR1b: build steps and build hosts (builder)

Package `daemon/aviaryd` (Swift) only.
- `daemon/aviaryd/Images/BuildDriver.swift:387-410`: a step `base.browser`
  (`browserInstallStepName`, script `browserInstallScript =
  "/usr/local/libexec/aviary-install-browser"`) after `base.node` and before
  `agent.install`; the agent's install becomes index 3 and verify index 4. Update the doc
  comments ("two install steps").
- `daemon/aviaryd/VM/BuildNetwork.swift:95-100` `commonBuildRules`: add
  `storage.googleapis.com:443` (id `chrome-for-testing`) and `registry.npmjs.org:443` (id
  `npm-registry`); update the doc comment.
- Tests: `daemon/aviaryd/Images/Tests/AviaryImagesTests/BuildDriverTests.swift` (step order,
  names, indexes) and `daemon/aviaryd/VM/Tests/AviaryVMTests/BuildNetworkTests.swift`.
- Acceptance: `scripts/timed.sh 15 .build/BR1b-images.log swift test --filter AviaryImagesTests`
  and `scripts/timed.sh 15 .build/BR1b-vm.log swift test --filter AviaryVMTests.BuildNetworkTests`,
  both exit 0; `make lint-swift`
  reports nothing in the changed files.
- Not in this task: building the image (the manager does it after BR12, stating the cost).

### BR2: guest proxy (builder-boundary)

- Files: new `guest/linux/internal/browser/` (`chromium.go` start, stop, pipe; `cdp.go` message
  ids and sessions; `proxy.go` agent endpoint; `lock.go`; `screencast.go`; `targets.go`;
  `profile.go` pack and unpack per R17; tests next to each), `guest/linux/cmd/aviary-guest/main.go`
  (serve `PortBrowser`, `:45` port list, `:113-135` listen loop), `guest/linux/internal/agent/agent.go`
  (start the browser service with the run and stop it, next to the containers start `:754`
  and stop `:306`, `:674`).
- Design: the proxy is the only client of the Chromium pipe (R2, R3). It rewrites message
  ids so that the agent's connection, the host's connection and its own calls never clash;
  routes events by `sessionId` to the client that owns the session; broadcasts target events.
  It serves `/json/version` with `webSocketDebuggerUrl` pointing at itself. It applies the lock
  (R10), the page limit (R21), the permissions (R20) and the download path (R19) once per
  browser. It writes one `browserEvent` (R11) per agent command that changes state, and per
  person action received from the host.
- WebSocket: use `golang.org/x/net/websocket` (x/net v0.62.0 is already in the module graph,
  `guest/linux/go.mod`); move it to a direct requirement without network
  (`GOFLAGS=-mod=mod`, module cache). If it is not in the cache, write a minimal RFC 6455
  server for text frames in `browser/ws.go` and say so.
- Read: plan sections 1 to 6; R1 to R4, R8 to R11, R17, R19 to R21;
  `guest/linux/internal/sshgate/sshgate.go:144-200` (a guest service of the same shape);
  `guest/linux/internal/proto/control.go:1459-1571` (containers messages).
- Security negative tests: a connection to 9222 from a non-loopback address is refused; the
  agent cannot reach the pipe or any Chromium port (`ss -ltn` equivalent in a test: Chromium
  is started with the pipe only); a held `Input.dispatchMouseEvent` does not reach Chromium
  while the lock is held and fails after the timeout (use an injected clock, no wall-clock
  wait); the 21st `Target.createTarget` closes the oldest tab the agent is not in; a
  malformed CDP message from the agent closes only the agent's connection.
- Tests use a fake Chromium (a pipe pair that answers canned CDP), never a real browser.
- Acceptance: `cd guest/linux && scripts/timed.sh 10 ../../.build/BR2-test.log $GO test ./internal/browser/... ./internal/agent/... ./cmd/...`
  exits 0; `make lint` clean.

### BR3: the `browser` trace event (builder)

Swift only. The event is host-only, like `advisor`: the daemon writes it from the guest
proxy's `browserEvent` (BR4); the Go wire list of agent kinds (`gateway/internal/wire/event.go:225-227`)
does not change (checked at f1e408b: `advisor` is not in it either).
- Files: `shared/AviaryKit/Sources/AviaryKit/Models/Event.swift` (`EventKind` `:47-52`, add
  `browser` after `advisor`, in a new file `Models/BrowserEvent.swift` with a typed
  reader `BrowserStep(event:)` modelled on `AdvisorStep(event:)` (`Models/AdvisorEvent.swift`), holding the attributes of R11 and nothing else),
  `apps/Aviary/Core/Sources/TraceLanes.swift` (`:5-14`, a lane `browser = "Browser"` after
  `advisor`, and wherever the lanes map kinds to lanes in that file), their tests
  (`shared/AviaryKit/Tests/AviaryKitTests/`, `apps/Aviary/Core/Tests/`).
- A test proves an `Input.insertText` or `DOM.setFileInputFiles` value can never be stored:
  the type has no field for it, and building a step from attributes that carry a `text` or
  `files` key drops them.
- Read: `docs/trace-contract.md:16-48` (kinds and the `advisor` rules), R11.
- Acceptance: `scripts/timed.sh 10 .build/BR3-kit.log swift test --filter AviaryKitTests`,
  `scripts/timed.sh 10 .build/BR3-core.log swift test --filter AviaryAppCoreTests`;
  `make lint-swift` reports nothing in the changed files.
- The manager updates `docs/trace-contract.md` (builders do not touch `docs/`).

### BR4: wire messages, daemon relay, XPC (builder-boundary)

- Files: `guest/linux/internal/proto/limits.go` (R1), new `guest/linux/internal/proto/browser.go`
  and `browser_test.go`; `shared/AviaryKit/Sources/AviaryKit/Guest/GuestPorts.swift`,
  `shared/AviaryKit/Sources/AviaryKit/Guest/ControlMessage.swift` (`:56` protocol), new
  `shared/AviaryKit/Sources/AviaryKit/Guest/BrowserMessage.swift`; new
  `daemon/aviaryd/Runs/RunBrowser.swift` (state holder like `RunContainers.swift:4-72`);
  `daemon/aviaryd/Runs/RunSession.swift:169-171` (add `browser`); `daemon/aviaryd/Telemetry/GuestChannels.swift`
  (open `PortBrowser` like `openBulk` `:906-925`); `daemon/aviaryd/Runs/RunCoordinator.swift`
  (serving calls next to `:3921-3990`); new `daemon/aviaryd/Daemon/Service/BrowserRequests.swift`
  (like `ContainerRequests.swift:8-44`); `daemon/aviaryd/Daemon/Service/DaemonAPI.swift`
  (handlers next to `:1383-1445`); `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`
  (methods next to `:616-647`), `ProtocolVersion.swift:10` (46), new `XPC/BrowserTypes.swift`
  (like `ContainerTypes.swift`), `XPC/DaemonConnection.swift:797-835`,
  `apps/Aviary/Core/Sources/DaemonClient.swift:778-800`.
- Messages (R8): `browserTabs {tabs:[{id,title,url,loading,openerId}], agentTarget, viewed}`;
  `browserFrame {target, seq, width, height}` + JPEG body; `browserFocus {target, kind:
  none|text|secret, autocomplete, host}`; `browserDialog {target, id, type, message,
  defaultPrompt}`; `browserDownloads {items:[{id,name,bytes,total,state}]}`; `browserEvent`
  (R11). Host to guest: `browserWatch {target, maxWidth, maxHeight}`; `browserInput {target,
  kind: mouse|wheel|key|text, ...}` with the CDP fields; `browserAction {kind: new|close|
  activate|navigate|back|forward|reload|moveDownload, target, url, downloadId}`;
  `browserDialogAnswer {id, accept, promptText}`; `browserLock {held}`; `browserProfile
  {restore|save}`.
- XPC methods: `browserState(run)`, `browserWatch(run, target, size)`, `browserFrames(run,
  afterSeq)` (latest frame only), `browserInput(run, input)`, `browserAction(run, action)`,
  `browserDialogAnswer(run, answer)`, `browserLock(run, held)`. Only for a running run owned
  by the caller, as `openSSH` checks today.
- Security negative tests: a frame over 8 MiB is refused; a `browserInput` for a run the
  caller does not own is refused; an older guest (protocol 12) gets the clear refusal line;
  unknown message types close the stream.
- Acceptance: guest `$GO test ./internal/proto/...`; `swift test --filter AviaryKitTests`;
  `swift test --filter AviarydTests` (name checked with Haiku in `Package.swift:151-170`);
  `swift test --filter AviaryAppCoreTests`; all under `scripts/timed.sh 10`; `make lint`.

### BR5: agent MCP config and guide (builder; guide text by a smaller model)

- Files: `daemon/aviaryd/Runs/RunCoordinator.swift:442-450` and `:2660-2661` (add the
  `aviary-browser` server to the run's `.mcp.json` and to its allowlist), the Codex config
  (not found by the mapping: find with Haiku where Codex starts in the guest,
  `guest/linux/internal/run/`; write `[mcp_servers.aviary-browser]` with `command =
  "chrome-devtools-mcp"`, `args = ["--browserUrl", "http://127.0.0.1:9222"]` into the run's
  `~/.codex/config.toml`), `daemon/aviaryd/Runs/AgentGuide.swift:77` (guide text).
- Guide text, plain English, at most 8 lines: there is a browser; use the `aviary-browser`
  tools; the person sees every tab; when a site needs a sign-in, ask the person to sign in in
  the Browser tab and wait; never ask for a password in chat; pages served from the VM are
  marked to the person.
- Acceptance: `swift test --filter AviarydTests` and the guest `$GO test ./internal/run/...`
  under `scripts/timed.sh 10`; `make lint`.

### BR6: the Browser tab (builder)

- Files: `apps/Aviary/Features/Runs/RunTracePage.swift` (`TraceTab` `:8-23`: add `browser`
  after `terminal`; navigation `:289-292`; tab bar `:364-370`; switch `:372-400`; title and
  symbol `:482-495`, symbol `globe`), new `apps/Aviary/Features/Runs/RunBrowserTab.swift`,
  new `apps/Aviary/Core/Sources/RunBrowserModel.swift` (like `RunContainersModel.swift:6-58`),
  new `apps/Aviary/Core/Sources/BrowserKeyMap.swift` (Mac key events to CDP
  `Input.dispatchKeyEvent` fields), tests in `apps/Aviary/Core/Tests/`.
- Layout: the mockup `docs/mockups/aviary-app.html` is the reference (tab strip with the
  agent mark, address field with Back, Forward, Reload, the Protected toggle, Take control,
  frame view, status line with Downloads). Colours from `DesignSystem/Tokens.swift`; the
  "Made in the VM" orange is a new token `browserVM` `#FF8A1F` (dark and light).
- Behaviour: the view follows `agentTarget` until the person picks a tab; a tab opened by a
  page (`openerId`) becomes the viewed tab, and on close the view returns to its opener;
  the address field navigates on Return; Command-V sends `text` input with the clipboard;
  Command-C asks the page selection (action `copySelection`, added to `browserAction`) and
  puts it on the clipboard; frames are drawn at the view's size, input points scaled back.
- Tests (Core, no UI): key map; point scaling; follow and return rules; "Made in the VM"
  detection per R18 with each listed host.
- Acceptance: `swift test --filter AviaryAppCoreTests` and `make test-xcode` under
  `scripts/timed.sh` (10 and 20 minutes); `make lint`.

### BR7: dialogs, file chooser, downloads, HTTP Basic, permissions (builder)

- Files: `guest/linux/internal/browser/dialogs.go` and test (new; the guest side: listen to
  `Page.javascriptDialogOpening`, `Page.fileChooserOpened` after
  `Page.setInterceptFileChooserDialog`, `Browser.downloadWillBegin`/`downloadProgress`,
  `Fetch.authRequired`), `apps/Aviary/Features/Runs/BrowserSheets.swift` (new: dialog sheet,
  file picker over the project folder and Downloads, HTTP Basic sheet with a secure field
  whose value goes through BR10's secret path), `RunBrowserModel.swift` (BR6's file; this task
  adds the dialog and download state only; coordinate: BR7 runs after BR6).
- Behaviour: plan section 6. The first answer wins, from the person or the agent; the other
  side gets "already answered".
- Acceptance: guest `$GO test ./internal/browser/...`, `swift test --filter
  AviaryAppCoreTests`, `make test-xcode`, all under `scripts/timed.sh`; `make lint`.

### BR8: Take control and follow the agent (builder-boundary)

- Files: `RunBrowserModel.swift` and `RunBrowserTab.swift` (after BR7), `guest/linux/internal/browser/lock.go`
  (BR2's file; this task adds the host side wiring and the release on disconnect).
- Behaviour: Take control sends `browserLock {held:true}`; the status line says the agent's
  clicks wait; Release sends `held:false`; closing the tab, the window or the app releases;
  a lost guest connection releases in the guest after 10 s with no host heartbeat.
- Security negative tests: the lock is released when the host connection drops; an agent
  command queued under the lock runs after release in its original order; a held command
  that times out returns R10's error and is traced.
- Acceptance: as BR2 and BR6.

### BR9: the swap in the gateway (builder-boundary)

- Files: `gateway/internal/inject/` (new `browser.go`, `browser_test.go`, `site.go` with
  R12; hooks in `exchange.go`: the request swap next to the header swap and body guard
  `:120-145`, the response `Set-Cookie` rewrite next to `:247-249` in `forward` (`:184-262`);
  `mask.go:17-60` (`placeholderGuard`) extended with the `avs_` needle per R14; anchors checked
  at commit f1e408b), `gateway/internal/wire/` (new frames `SetBrowserSecret {scope, site, fake,
  secret}`, `BrowserCookies {scope, items:[{site, name, placeholder, value, attrs}]}`,
  `BrowserCookieSeen` from the injector to the daemon), `gateway/cmd/av-injector/main.go:46`
  if a flag is needed.
- SG-2 found that every non-bypass HTTPS host is terminated: no change in
  `gateway/internal/proxy/`. Wire frames follow the pattern of `SetSecret`
  (`gateway/internal/wire/secret.go`, registered in `message.go`).
- Behaviour: R12 to R15. The real values come from the daemon (BR11) and are kept in memory
  only; the injector never writes them to disk or logs.
- Security negative tests: a placeholder to another site (refused); a look-alike domain
  (`example.com.evil.test`); a placeholder in a redirect `Location` to another site; a cookie
  set for a parent domain (`Domain=.example.com`) used on a subdomain (allowed) and on
  another registrable domain (refused); a body over 1 MiB (unchanged, traced); a
  percent-encoded and a JSON-escaped real value; a chunked body; a fake that appears twice;
  no real value in any log line (grep the test log).
- Acceptance: `cd gateway && scripts/timed.sh 10 ../.build/BR9-test.log $GO test ./internal/inject/... ./internal/wire/...`
  exits 0; `make lint` clean.

### BR10: secret typing and the Protected toggle (builder-boundary)

- Files: `apps/Aviary/Core/Sources/BrowserSecretTyping.swift` (new: fake per key per R13,
  backspace, paste, real value kept in memory until hand-off, then zeroed), `RunBrowserModel.swift`
  and `RunBrowserTab.swift` (after BR8: Protected toggle per site for the run, shield states
  of the mockup, typing state), `shared/AviaryKit/Sources/AviaryKit/XPC/AviaryDaemonProtocol.swift`
  and `BrowserTypes.swift` (BR4's files: add `browserSecret(run, host, user, fake, secret)`),
  `daemon/aviaryd/Credentials/` (new `BrowserSecretStore.swift` on top of
  `KeychainSecretStore.swift:6-35`; item names per R16), `daemon/aviaryd/Daemon/Service/BrowserRequests.swift`
  (BR4's file: the handler pushes `SetBrowserSecret` to the injector).
- Detection: on focus change the guest sends `browserFocus` (BR4); kind `secret` for R13's
  field types. On "Made in the VM" pages (R18) the fake is bound to no site and nothing is
  stored.
- Protected off for a site: keys pass through as `text` input after the app shows the warning
  once per site per run.
- Security negative tests: the real value never appears in a `browserInput` frame (unit test
  on the model's output); it is zeroed after hand-off; a secret for a run the caller does
  not own is refused; nothing is stored for a VM page.
- Acceptance: `swift test --filter AviaryAppCoreTests`, `swift test --filter AviarydTests`,
  `swift test --filter AviaryCredentialsTests` (name checked in `Package.swift:89-103`),
  `make test-xcode`, all under `scripts/timed.sh`; `make lint`.

### BR11: browser data scopes and Settings > Browser (builder-boundary)

- Files: new `daemon/aviaryd/Runs/BrowserData.swift` (scope ids per R16, the encrypted cookie
  store, profile tar keep and hand-back per R17, removal), `daemon/aviaryd/Runs/RunCoordinator.swift`
  (start `:363`: restore before the browser starts; stop `:592` and finish `:1813`: save;
  resume `:2867-3051`: nothing lost), `daemon/aviaryd/Storage/RunDelete.swift:51` (remove the
  `run-` scope), `daemon/aviaryd/Storage/DataFolder.swift:14-21` (a `browser` subfolder),
  `apps/Aviary/Features/Runs/NewRunSheet.swift` (a "Browser data" picker after the model
  control `:153`; `NewRunChoice.swift:7` field), `apps/Aviary/Features/Settings/SettingsPage.swift:11-36`
  and `:108-118` (a `browser` tab), new `apps/Aviary/Features/Settings/BrowserSection.swift`
  (like `CredentialsSection.swift:10-15`), XPC methods `browserSignIns()`,
  `removeBrowserSignIns(filter)`, `setBrowserScope(run, scope)` (BR4's files).
- Text in the New Run sheet for a shared scope: "Every run in this scope can use these
  sign-ins. The agent acts as you on those sites, without seeing your passwords."
- Security negative tests: the cookie file is unreadable without the Keychain key; a removed
  sign-in is gone from Keychain, the cookie file and the injector's memory; deleting a run
  removes only its `run-` scope; a tar entry with `..` or an absolute path is refused on
  restore (guest side, BR2's `profile.go` gets the check; coordinate).
- Acceptance: `swift test --filter AviarydTests`, `swift test --filter AviaryAppCoreTests`,
  `make test-xcode`, guest `$GO test ./internal/browser/...`, all under `scripts/timed.sh`;
  `make lint`.

### BR12: VM scenario `g-browser` (builder)

- Files: new `tests/integration/runner/RunBrowserScenario.swift` (like
  `RunContainersScenario.swift:12-14`), `tests/integration/runner/Scenario.swift:31-98`
  (register it).
- Checks: SG-1 steps 3 to 5 through the real proxy; three tabs and the agent mark; a popup
  returns to its opener; a `confirm` answered by the host; a download lands in
  `/home/agent/Downloads` and moves to the project folder; the lock holds an agent click; a
  sign-in on a local test server in the VM made "real" through a test-only site override,
  after which a search of `/var/lib/aviary-browser` and `/home/agent` finds no real cookie
  value or password, only `avs_` placeholders and fakes; stop, resume, still signed in;
  scope "This project", a second run is signed in; removal signs both out.
- Run: `AVIARY_ALLOW_VM=1 scripts/timed.sh 45 .build/BR12-vm.log make test-integration SCENARIO=g-browser`
  (`Makefile:92-96`), only after the manager has built the new base image.
- Acceptance: the scenario passes; `make lint`.

## 4. Records the manager writes

- Amendment C94 in `docs/v1-amendments.md`: the agent browser (ports, users, the swap, the
  scopes, the event kind), with the owner's words of 19 December 2026.
- `docs/trace-contract.md`: the `browser` kind (R11).
- `docs/owner-test-plan.md`: plan section 11 as a new numbered entry.
- `docs/HANDOVER.md` section 14 and `docs/plans/remaining-tasks.md`: G built.

## 5. Review

One Opus review of the whole stage when BR12 passes, with extra weight on: BR2 (lock, pipe-only
Chromium, id rewriting), BR9 (site binding, refusal, encodings, no value in logs), BR10 (real
value never in a frame, zeroing), BR11 (cookie file encryption, tar restore). Output:
`docs/reviews/g-browser-review.md`. Faults go back to the same builder; Opus then checks only
the fixes.

## 6. Cost

12 tasks, 6 of them boundary. Expected: about 12 builder runs plus a review, two spikes and
one base image build (state its time before starting).
