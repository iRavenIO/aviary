import AviaryKit
import Foundation

// Scenario `g-browser`. Three runs with the bash agent
// in Open network mode on one project, browser scope "This project" (the default). The agent
// side is a Node script that speaks CDP to the guest proxy at 127.0.0.1:9222 (never to Chromium
// itself) and drives chrome-devtools-mcp; the person's side is the daemon's browser XPC calls,
// as the app makes them. Every measurement is printed.
//
// Not covered here, because no product or harness part exists for it:
// - A password sign-in on a test site "made real" by a test-only site override: the gateway has
//   no such override and the harness has no https fixture on the Mac. The cookie half is
//   proved on a public site (github.com) instead; the password half is checked by hand.
// - Stop and Resume: the CLI has no Resume word (only the app's `startRun(resumeOf:)` with an
//   attach). The second run of the same project proves the kept sign-in instead.

/// `g-browser`: the run's browser end to end in a real VM.
struct BrowserScenario: HostScenario {
    let info = ScenarioInfo(
        name: "g-browser", task: 0, boots: true,
        summary: "Agent browser: the proxy, three tabs and the agent mark, pictures, "
            + "chrome-devtools-mcp, a popup, a confirm the host answers, a download moved to "
            + "the project, the lock, cookie placeholders, the project scope and its removal",
        steps: RunKit.steps + [
            "Start run A with a bash agent in Open network mode",
            "The agent reads /json/version and opens three HTTPS tabs through the proxy",
            "The host sees the tabs and the agent mark; watches a tab and gets a picture",
            "chrome-devtools-mcp lists, navigates, snapshots and clicks through the proxy",
            "A popup has its opener; closing the watched popup returns the view to the opener",
            "A confirm waits for the host's answer",
            "A download lands in /home/agent/Downloads and moves to the project folder",
            "The host takes the lock; an agent click waits until the release",
            "github.com cookies read over CDP are avs_ placeholders; no plain real _octo in the VM",
            "Stop run A; run B of the same project has the same placeholders",
            "Remove the project scope; stop run B; run C has no github.com cookies",
            RunKit.end,
        ],
        downloads: "Public pages (example.com, example.org, www.iana.org, github.com), in the VM "
            + "through the gateway",
        vmBoots: "3 runs after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    /// The text of the download the page makes.
    static let downloadText = "aviary br12 download"
    static let downloadName = "aviary-br12.txt"

    /// The agent's side: one CDP command per call, over the proxy's WebSocket.
    static let agent = #"""
        const fs = require('fs'); const http = require('http'); const {spawn} = require('child_process');
        const log = (k, v) => console.log(`G-${k}:${JSON.stringify(v)}`);
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const cmd = process.argv[2], arg = process.argv[3];
        let ws, id = 0; const pend = new Map(); const ls = [];
        function connect() {
          ws = new WebSocket('ws://127.0.0.1:9222/devtools/browser/aviary');
          ws.onmessage = e => { const m = JSON.parse(e.data);
            if (m.id && pend.has(m.id)) { const p = pend.get(m.id); pend.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); }
            else ls.slice().forEach(f => f(m)); };
          return new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error('websocket error')); });
        }
        function send(method, params = {}, sessionId, ms = 60000) {
          const i = ++id; const msg = {id: i, method, params}; if (sessionId) msg.sessionId = sessionId;
          ws.send(JSON.stringify(msg));
          return new Promise((res, rej) => { pend.set(i, {res, rej}); setTimeout(() => { if (pend.has(i)) { pend.delete(i); rej(new Error('timeout ' + method)); } }, ms); });
        }
        function waitEvent(pred, ms) {
          return new Promise(res => { const f = m => { if (pred(m)) { ls.splice(ls.indexOf(f), 1); res(m); } };
            ls.push(f); setTimeout(() => { const k = ls.indexOf(f); if (k >= 0) { ls.splice(k, 1); res(null); } }, ms); });
        }
        async function attach(t) {
          const {sessionId} = await send('Target.attachToTarget', {targetId: t, flatten: true});
          await send('Page.enable', {}, sessionId); await send('Runtime.enable', {}, sessionId); return sessionId;
        }
        async function open(url) {
          const {targetId} = await send('Target.createTarget', {url: 'about:blank'});
          const s = await attach(targetId);
          const load = waitEvent(m => m.sessionId === s && m.method === 'Page.loadEventFired', 30000);
          await send('Page.navigate', {url}, s); await load; return {targetId, s};
        }
        async function ev(s, expr, gesture = false, ms = 60000) {
          const r = await send('Runtime.evaluate', {expression: expr, returnByValue: true, awaitPromise: true, userGesture: gesture}, s, ms);
          return r.result.value;
        }
        async function jar() {
          try { return (await send('Storage.getCookies', {})).cookies; }
          catch (e) { const t = await open('about:blank'); return (await send('Network.getAllCookies', {}, t.s)).cookies; }
        }
        // The test page logs once at each level, then throws one uncaught exception.
        const q8script = p => "['log','info','warn','error','debug'].forEach(l => console[l]('" + p + "' + l)); setTimeout(() => { throw new Error('" + p + "exc'); }, 0); 'ok'";
        const steps = {
          tabs3: async () => {
            const ids = []; let title = '';
            for (const u of ['https://example.com/', 'https://example.org/', 'https://www.iana.org/']) {
              const t = await open(u); ids.push(t.targetId); if (!title) title = await ev(t.s, 'document.title');
            }
            log('tabs3', {ids, title});
          },
          popup: async () => {
            await send('Target.setDiscoverTargets', {discover: true});
            const s = await attach(arg);
            const p = waitEvent(m => m.method === 'Target.targetCreated' && m.params.targetInfo.type === 'page' && m.params.targetInfo.openerId, 15000);
            await ev(s, "window.open('https://example.org/', 'signin', 'popup,width=500,height=600'); 'ok'", true);
            const m = await p;
            log('popup', m ? {popup: m.params.targetInfo.targetId, opener: m.params.targetInfo.openerId} : {error: 'no targetCreated with openerId'});
          },
          p6page: async () => {
            const t = await open('https://example.com/');
            await ev(t.s, "document.body.innerHTML = '<a id=l href=\"https://example.org/\" style=\"position:absolute;left:0;top:0;width:390px;height:190px;display:block\">next</a><input id=a style=\"position:absolute;top:300px\"><input id=b style=\"position:absolute;top:340px\">'; document.getElementById('a').focus(); 'ok'");
            const box = await ev(t.s, "(() => { const r = document.getElementById('l').getBoundingClientRect(); return {x: r.x + r.width / 2, y: r.y + r.height / 2}; })()");
            log('p6page', {target: t.targetId, x: box.x, y: box.y});
          },
          shots: async () => {
            const t = await open('https://www.iana.org/');
            const png = d => { const b = Buffer.from(d, 'base64'); return {w: b.readUInt32BE(16), h: b.readUInt32BE(20), bytes: b.length}; };
            const view = png((await send('Page.captureScreenshot', {format: 'png'}, t.s)).data);
            const jpeg = Buffer.from((await send('Page.captureScreenshot', {format: 'jpeg', quality: 80}, t.s)).data, 'base64').length;
            const m = await send('Page.getLayoutMetrics', {}, t.s); const c = m.cssContentSize || m.contentSize;
            const full = png((await send('Page.captureScreenshot', {format: 'png', captureBeyondViewport: true, clip: {x: 0, y: 0, width: c.width, height: c.height, scale: 1}}, t.s)).data);
            log('shots', {view, jpegBytes: jpeg, css: {w: c.width, h: c.height}, full});
          },
          p6read: async () => {
            const s = await attach(arg);
            log('p6read', await ev(s, "({href: location.href, active: document.activeElement ? document.activeElement.id : '', w: innerWidth, h: innerHeight})"));
          },
          q8pre: async () => {
            const t = await open('https://example.com/');
            await ev(t.s, q8script('Q8-pre-')); await sleep(800);
            log('q8pre', {target: t.targetId});
          },
          q8live: async () => {
            const s = await attach(arg);
            await ev(s, q8script('Q8-live-')); await sleep(800);
            log('q8live', {ok: true});
          },
          close: async () => { await send('Target.closeTarget', {targetId: arg}); log('close', {ok: true}); },
          confirm: async () => { const s = await attach(arg); log('confirm', {value: await ev(s, "confirm('Aviary confirm?')", false, 120000)}); },
          download: async () => {
            const s = await attach(arg);
            await ev(s, "const b = new Blob(['" + process.env.G_TEXT + "'], {type: 'text/plain'}); const a = document.createElement('a'); a.href = URL.createObjectURL(b); a.download = '" + process.env.G_NAME + "'; document.body.appendChild(a); a.click(); 'ok'", true);
            await sleep(2000); log('download', {ok: true});
          },
          click: async () => {
            const s = await attach(arg); log('armed', {ok: true});
            while (!fs.existsSync('/tmp/g-go')) await sleep(100);
            const t = Date.now();
            await send('Input.dispatchMouseEvent', {type: 'mousePressed', x: 5, y: 5, button: 'left', clickCount: 1}, s, 150000);
            await send('Input.dispatchMouseEvent', {type: 'mouseReleased', x: 5, y: 5, button: 'left', clickCount: 1}, s, 150000);
            log('clicked', {ms: Date.now() - t});
          },
          cookies: async () => {
            if (arg) await open(arg);
            const cs = (await jar()).filter(c => c.domain.endsWith('github.com'));
            log('cookies', cs.map(c => ({name: c.name, len: c.value.length, avs: c.value.startsWith('avs_'), httpOnly: c.httpOnly, session: !!c.session, value: c.value.startsWith('avs_') ? c.value : c.value.slice(0, 4) + '...'})));
          },
          mcp: async () => {
            const p = spawn(process.env.G_MCP || 'chrome-devtools-mcp', ['--browserUrl', 'http://127.0.0.1:9222'], {stdio: ['pipe', 'pipe', 'pipe']});
            let err = ''; p.stderr.on('data', d => { err = (err + d).slice(-1500); });
            p.on('error', e => { log('mcp', {error: 'spawn ' + e.message}); process.exit(1); });
            let buf = ''; const mp = new Map(); let mid = 0;
            p.stdout.on('data', d => { buf += d; let i;
              while ((i = buf.indexOf('\n')) >= 0) { const line = buf.slice(0, i); buf = buf.slice(i + 1);
                let m; try { m = JSON.parse(line); } catch (e) { continue; }
                if (m.id && mp.has(m.id)) { mp.get(m.id)(m); mp.delete(m.id); } } });
            const rpc = (method, params) => new Promise((res, rej) => { const i = ++mid; mp.set(i, res); p.stdin.write(JSON.stringify({jsonrpc: '2.0', id: i, method, params}) + '\n'); setTimeout(() => { if (mp.has(i)) { mp.delete(i); rej(new Error('timeout ' + method + ' ' + err.slice(-300))); } }, 90000); });
            const text = r => r.error ? 'ERROR ' + JSON.stringify(r.error) : (r.result && r.result.content || []).map(c => c.text || '').join('\n');
            await rpc('initialize', {protocolVersion: '2025-06-18', capabilities: {}, clientInfo: {name: 'g-browser', version: '0'}});
            p.stdin.write(JSON.stringify({jsonrpc: '2.0', method: 'notifications/initialized', params: {}}) + '\n');
            const tools = ((await rpc('tools/list', {})).result || {}).tools || [];
            const pages = text(await rpc('tools/call', {name: 'list_pages', arguments: {}}));
            const pm = pages.match(/(\d+):/); const pageId = pm ? Number(pm[1]) : 0;
            const nav = text(await rpc('tools/call', {name: 'navigate_page', arguments: {pageId, type: 'url', url: 'https://example.com/'}}));
            const snap = text(await rpc('tools/call', {name: 'take_snapshot', arguments: {pageId}}));
            const um = snap.match(/uid=(\S+) link/);
            const click = um ? text(await rpc('tools/call', {name: 'click', arguments: {pageId, uid: um[1]}})) : 'no link uid';
            const list = await new Promise(r => http.get('http://127.0.0.1:9222/json/list', res => { let b = ''; res.on('data', d => b += d); res.on('end', () => r(JSON.parse(b))); }).on('error', e => r([])));
            log('mcp', {tools: tools.length, pages: pages.slice(0, 120), navigated: !nav.startsWith('ERROR'), snapshot: !!um, clicked: um ? !click.startsWith('ERROR') : false, click: click.slice(0, 120), listed: list.length, err: err.split('\n').filter(l => /error|could not|fail|refus|denied/i.test(l)).join(' | ').slice(-600)});
            p.kill();
          },
        };
        (async () => { await connect(); await steps[cmd](); process.exit(0); })()
          .catch(e => { log(cmd, {error: e.message}); process.exit(1); });
        """#

    /// Run as root: count the files under the browser's home and the agent's home that hold a
    /// real `_octo` value (GitHub's shape `GH1.1.<digits>.<digits>`). Chromium on Linux keeps
    /// cookie values encrypted, so this is only a second guard, for a value that leaked in
    /// plain text (a log, a page's storage); the cookie check itself reads the jar over CDP.
    static let search = #"""
        for d in /var/lib/aviary-browser /home/agent; do
          r=$(grep -rlaE 'GH1\.1\.[0-9]{5,}\.[0-9]{9,}' "$d" 2>/dev/null)
          echo "$d real=$(printf '%s' "$r" | grep -c .) [$(printf '%s' "$r" | head -3 | tr '\n' ' ')]"
        done
        """#

    /// Run as root: the browser's NSS database, as the browser user reads it.
    static let nssList = #"""
        runuser -u browser -- certutil -d sql:/var/lib/aviary-browser/.pki/nssdb -L 2>&1 | tail -n +4
        """#

    /// Run as root: the profile's cookie files and the time, to tell a late flush from a lost save.
    static let profileInfo = #"""
        date +%T; ls -la --time-style=+%T /var/lib/aviary-browser/profile/Default/ 2>&1 | grep -i -E 'cookie|total'
        """#

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }
        let daemon = ApplyKit.connect(session)

        // Run A.
        var known = Set(try await session.activeRunIDs())
        let (a, idA, project) = try await Self.startRun(session, besides: known)
        known.insert(idA)
        print("  G run A: \(idA), project folder in the VM \(project)")

        // Tabs, a picture and the MCP server through the real proxy. The first connection starts Chromium.
        try await a.rootSession()
        let version = try await a.guest.ask(
            "echo VERSION:$(curl -s -m 30 http://127.0.0.1:9222/json/version | tr -d '\\n')",
            key: "VERSION", timeout: .seconds(120))
        // The guest put the run CA in the browser's NSS database before Chromium started
        // (it refuses to start Chromium otherwise); the HTTPS tabs below prove it is trusted.
        let nss = try await a.root(2, Self.nssList)
        checks.expect(
            nss.words.contains("aviary-run"), "G0",
            "the guest put the run CA in the browser's NSS database",
            measured: "\(nss.status) \(nss.words.prefix(300))")
        checks.expect(
            version.contains("/devtools/browser/aviary"), "G1",
            "/json/version of the proxy names the agent's WebSocket", measured: version)
        let tabs = try await a.step("tabs3", timeout: .seconds(180))
        let ids = (tabs["ids"] as? [String]) ?? []
        checks.expect(
            ids.count == 3 && (tabs["title"] as? String) == "Example Domain", "G1",
            "the agent opens three HTTPS tabs through the gateway (run CA in NSS)",
            measured: "\(ids.count) ids, title \(tabs["title"] ?? tabs["error"] ?? "none")")
        let users = try await a.guest.ask(
            "echo USERS:$(ps -eo user=,comm= | awk '$2 ~ /chrome/ {print $1}' | sort -u | tr '\\n' ' ')",
            key: "USERS")
        checks.expect(
            users.split(separator: " ") == ["browser"], "G1",
            "Chromium runs as the browser user only", measured: users)
        guard let t1 = ids.first else {
            try checks.finish()
            return
        }

        let state = try await daemon.browserState(BrowserStateRequest(runId: idA))
        let tabIds = Set(state.tabs.map(\.id))
        checks.expect(
            state.supported && ids.allSatisfy(tabIds.contains)
                && tabIds.contains(state.agentTarget),
            "G2", "the host sees the three tabs and the agent mark is on one of them",
            measured: "supported \(state.supported), \(state.tabs.count) tabs, agent "
                + "\(state.agentTarget.prefix(8)), ids \(state.tabs.map { $0.id.prefix(8) })")

        _ = try await daemon.browserWatch(
            BrowserWatchRequest(runId: idA, target: t1, maxWidth: 1280, maxHeight: 800))
        var frame: BrowserFrameRow?
        for _ in 0..<60 where frame == nil {
            frame = try await daemon.browserFrames(BrowserFramesRequest(runId: idA, afterSeq: 0))
                .frame
            if frame == nil { try await Task.sleep(for: .milliseconds(500)) }
        }
        checks.expect(
            frame.map { $0.target == t1 && $0.jpeg.starts(with: [0xFF, 0xD8]) } ?? false, "G1",
            "the watched tab sends a JPEG picture to the host",
            measured: frame.map { "seq \($0.seq), \($0.width)x\($0.height), \($0.jpeg.count) B" }
                ?? "no picture in 30 s")

        // The browser's first tab opened the start page (the default) by itself.
        checks.expect(
            state.tabs.contains { $0.url.hasPrefix(BrowserStartPage.standard) }, "P3",
            "the first tab of the run's browser opens the start page with no step of the agent",
            measured: "\(state.tabs.map(\.url))")
        try await personInput(a, daemon, idA, checks)
        try await consoleLevels(a, daemon, idA, checks)
        // what an agent's screenshot costs at the browser's scale.
        print("  R4 screenshots: \(Self.flat(try await a.step("shots", timeout: .seconds(120))))")

        let onPath = try await a.guest.ask(
            "echo MCPPATH:$(command -v chrome-devtools-mcp || echo none)/$(ls /opt/nodejs/bin | tr '\\n' ' ')",
            key: "MCPPATH")
        checks.expect(
            !onPath.hasPrefix("none/"), "G1",
            "chrome-devtools-mcp, which the agent's MCP config names bare, is on the agent's PATH",
            measured: onPath)
        let mcp = try await a.step(
            "mcp",
            prefix: onPath.hasPrefix("none/") ? "G_MCP=/opt/nodejs/bin/chrome-devtools-mcp" : "",
            timeout: .seconds(300))
        checks.expect(
            (mcp["navigated"] as? Bool) == true && (mcp["snapshot"] as? Bool) == true
                && (mcp["clicked"] as? Bool) == true, "G1",
            "chrome-devtools-mcp navigates, takes a snapshot and clicks through the proxy",
            measured: Self.flat(mcp))

        // A popup and its opener.
        let popup = try await a.step("popup", t1)
        let popupId = (popup["popup"] as? String) ?? ""
        let withOpener = try await daemon.browserState(BrowserStateRequest(runId: idA)).tabs
            .first { $0.id == popupId }
        checks.expect(
            (popup["opener"] as? String) == t1 && withOpener?.openerId == t1, "G3",
            "a popup names its opener for the agent and for the host",
            measured: "\(Self.flat(popup)), host opener \(withOpener?.openerId.prefix(8) ?? "none")"
        )
        if !popupId.isEmpty {
            _ = try await daemon.browserWatch(
                BrowserWatchRequest(runId: idA, target: popupId, maxWidth: 1280, maxHeight: 800))
            _ = try await a.step("close", popupId)
            // The view's return to the opener is the app's rule (Core tests); the host
            // side here checks what the app needs for it: the popup leaves, the opener stays.
            var now = try await daemon.browserState(BrowserStateRequest(runId: idA))
            for _ in 0..<40 where now.tabs.contains(where: { $0.id == popupId }) {
                try await Task.sleep(for: .milliseconds(250))
                now = try await daemon.browserState(BrowserStateRequest(runId: idA))
            }
            checks.expect(
                !now.tabs.contains { $0.id == popupId } && now.tabs.contains { $0.id == t1 },
                "G3", "the closed popup leaves the host's tabs and its opener stays",
                measured: "\(now.tabs.count) tabs, viewed '\(now.viewed.prefix(8))'")
        }

        // A confirm the host answers.
        a.background("confirm", t1)
        var dialog: BrowserDialogRow?
        for _ in 0..<80 where dialog == nil {
            dialog = try await daemon.browserState(BrowserStateRequest(runId: idA)).dialog
            if dialog == nil { try await Task.sleep(for: .milliseconds(250)) }
        }
        if let dialog {
            _ = try await daemon.browserDialogAnswer(
                BrowserDialogAnswerRequest(runId: idA, id: dialog.id, accept: true))
        }
        let confirmed = try await a.collect("confirm")
        checks.expect(
            dialog?.dialogType == .confirm && (confirmed["value"] as? Bool) == true, "G4",
            "a confirm waits for the host and returns its answer to the page",
            measured: "dialog \(dialog.map { "\($0.dialogType) \($0.message)" } ?? "none"), "
                + "page got \(Self.flat(confirmed))")

        // A download, then Move to project folder.
        _ = try await a.step(
            "download", t1, prefix: "G_TEXT='\(Self.downloadText)' G_NAME=\(Self.downloadName)")
        var done: BrowserDownloadRow?
        for _ in 0..<120 where done == nil {
            done = try await daemon.browserState(BrowserStateRequest(runId: idA)).downloads
                .first { $0.state == .completed && $0.name == Self.downloadName }
            if done == nil { try await Task.sleep(for: .milliseconds(250)) }
        }
        let landed = try await a.guest.ask(
            "echo LANDED:$(ls -1 /home/agent/Downloads | wc -l)/$(stat -c %a:%G /home/agent/Downloads)",
            key: "LANDED")
        checks.expect(
            done != nil && !landed.hasPrefix("0/"), "G5",
            "the download completes in /home/agent/Downloads",
            measured:
                "host row \(done.map { "\($0.name) \($0.bytes) B" } ?? "none"), files/mode \(landed)"
        )
        if let done {
            _ = try await daemon.browserAction(
                BrowserActionRequest(runId: idA, kind: .moveDownload, downloadId: done.id))
        }
        let moved = try await a.guest.ask(
            "sleep 2; echo MOVED:$(cat '\(project)/\(Self.downloadName)' 2>&1)", key: "MOVED")
        checks.expect(
            moved == Self.downloadText, "G5", "Move to project folder puts the file in the project",
            measured: moved)

        // The lock holds an agent click.
        a.background("click", t1)
        let armed = try await a.collect("armed")
        _ = try await daemon.browserLock(BrowserLockRequest(runId: idA, held: true))
        let locked = try await daemon.browserState(BrowserStateRequest(runId: idA)).locked
        _ = try await a.guest.ask("touch /tmp/g-go; echo GO:ok", key: "GO")
        try await Task.sleep(for: .seconds(5))
        let early = try await a.guest.ask(
            "echo EARLY:$(grep -c G-clicked /tmp/g-click.out)", key: "EARLY")
        _ = try await daemon.browserLock(BrowserLockRequest(runId: idA, held: false))
        let clicked = try await a.collect("clicked")
        let waited = (clicked["ms"] as? Int) ?? 0
        checks.expect(
            armed["ok"] as? Bool == true && locked && early == "0" && waited >= 4000, "G6",
            "while the person holds the lock an agent click waits; it runs after the release",
            measured: "locked \(locked), done before release \(early), waited \(waited) ms, "
                + Self.flat(clicked))

        // Cookie placeholders, and no real value in the VM.
        let first = try await a.step("cookies", "https://github.com/", timeout: .seconds(120))
        let jarA = (first["list"] as? [[String: Any]]) ?? []
        // A cookie the page sets itself (document.cookie) never passes the gateway; only the
        // server's cookies can be placeholders: those GitHub sets by header, and every
        // HttpOnly one of 8 bytes or more.
        let served = jarA.filter {
            (($0["len"] as? Int) ?? 0) >= 8
                && ($0["httpOnly"] as? Bool == true
                    || ["_gh_sess", "_octo"].contains($0["name"] as? String))
        }
        let names = Set(served.compactMap { $0["name"] as? String })
        // a long plain value fails only when it cannot be the page's own script: an
        // HttpOnly one, or a name that came by header (GitHub's session cookies, or a name the
        // gateway made a placeholder of elsewhere in the jar). Other long plain values are
        // set by script (document.cookie, such as GHCC) and are listed as script-set.
        // Not covered: the gateway's own list of seen Set-Cookie names lives in the sealed
        // host store, which the runner cannot read.
        let placeheld = Set(
            jarA.filter { $0["avs"] as? Bool == true }.compactMap { $0["name"] as? String })
        let leaked = jarA.filter {
            (($0["len"] as? Int) ?? 0) >= 8 && $0["avs"] as? Bool != true
                && ($0["httpOnly"] as? Bool == true
                    || placeheld.contains($0["name"] as? String ?? "")
                    || ["_gh_sess", "_octo"].contains($0["name"] as? String))
        }
        checks.expect(
            names.isSuperset(of: ["_gh_sess", "_octo"])
                && served.allSatisfy { $0["avs"] as? Bool == true } && leaked.isEmpty, "G7",
            "every github.com cookie of 8 bytes or more (_gh_sess, _octo, every HttpOnly one) "
                + "is an avs_ placeholder in Chromium's jar, read over CDP",
            measured: Self.jarText(jarA))
        let found = try await a.root(3, Self.search)
        checks.expect(
            found.status == "0" && found.words.contains("/var/lib/aviary-browser real=0")
                && found.words.contains("/home/agent real=0"), "G7",
            "no real _octo value (GH1.1.) under /var/lib/aviary-browser or /home/agent",
            measured: "\(found.status) \(found.words)")
        let keyed = Self.placeholders(jarA)
        var scope = ""
        for _ in 0..<40 where scope.isEmpty {
            scope =
                try await daemon.browserSignIns(BrowserSignInsRequest()).entries
                .first { $0.site == "github.com" && $0.scope.hasPrefix("project-") }?.scope ?? ""
            if scope.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
        }
        checks.expect(
            !scope.isEmpty, "G8", "Settings lists the github.com sign-in in the project scope",
            measured: scope.isEmpty ? "no entry" : scope)

        let saved = try await a.root(5, Self.profileInfo)
        print("  G run A profile before stop: \(saved.words)")
        try await Self.stop(session, a, idA)
        let kept = FileManager.default.enumerator(
            at: session.layout.dataRoot.appendingPathComponent("browser"),
            includingPropertiesForKeys: [.fileSizeKey])?.compactMap { $0 as? URL }
            .map {
                "\($0.lastPathComponent) \((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)"
            }
        print("  G host browser data after stop A: \(kept ?? ["none"])")

        // Run B: the project scope brings the same placeholders back.
        let (b, idB, _) = try await Self.startRun(session, besides: known)
        known.insert(idB)
        try await b.rootSession()
        let restored = try await b.root(5, Self.profileInfo)
        print("  G run B profile before the browser starts: \(restored.words)")
        let jarB =
            (try await b.step("cookies", timeout: .seconds(120))["list"] as? [[String: Any]])
            ?? []
        let keyedB = Self.placeholders(jarB)
        checks.expect(
            !keyed.isEmpty && keyed.allSatisfy { keyedB[$0.key] == $0.value }, "G8",
            "a second run of the project is still signed in (same placeholders)",
            measured: "run A \(keyed.count) placeholders, run B \(Self.jarText(jarB))")

        // Remove the scope while run B uses it.
        if !scope.isEmpty {
            let removed = try await daemon.browserSignInsRemove(
                BrowserSignInsRemoveRequest(scope: scope))
            let left = try await daemon.browserSignIns(BrowserSignInsRequest()).entries
                .filter { $0.scope == scope }
            checks.expect(
                removed.removed > 0 && left.isEmpty, "G9",
                "removing the project scope clears its sign-ins",
                measured: "removed \(removed.removed), left \(left.count)")
        }
        try await Self.stop(session, b, idB)

        // Run C: signed out.
        let (c, idC, _) = try await Self.startRun(session, besides: known)
        let jarC =
            (try await c.step("cookies", timeout: .seconds(120))["list"] as? [[String: Any]])
            ?? []
        checks.expect(
            jarC.isEmpty, "G9", "a run after the removal has no github.com cookie",
            measured: Self.jarText(jarC))
        try await Self.stop(session, c, idC)

        print(
            "  G not covered: password sign-in on a test site (no test-only site override or "
                + "https fixture exists); Stop and Resume (no CLI word for Resume)")
        try checks.finish()
    }

    // MARK: Helpers

    /// A test page that logs at each level shows five rows plus one exception row in
    /// the console drawer's data, both for what it logged before the person watched it (the
    /// replay at the watch) and for what it logs while watched.
    private func consoleLevels(
        _ a: Driver, _ daemon: DaemonConnection, _ id: String, _ checks: Checks
    ) async throws {
        let page = try await a.step("q8pre", timeout: .seconds(120))
        guard let target = page["target"] as? String else {
            checks.expect(false, "Q8", "the agent opens the console test page", measured: "\(page)")
            return
        }
        _ = try await daemon.browserWatch(
            BrowserWatchRequest(runId: id, target: target, maxWidth: 1280, maxHeight: 800))
        var rows: [BrowserConsoleRow] = []
        func gather(_ prefix: String) async throws -> [BrowserConsoleRow] {
            for _ in 0..<30 {
                rows += try await daemon.browserState(BrowserStateRequest(runId: id)).console ?? []
                let got = rows.filter { $0.target == target && $0.text.contains(prefix) }
                if got.count >= 6 { return got }
                try await Task.sleep(for: .milliseconds(500))
            }
            return rows.filter { $0.target == target && $0.text.contains(prefix) }
        }
        func complete(_ got: [BrowserConsoleRow], _ prefix: String) -> Bool {
            let levels: [(String, String)] = [
                ("log", "log"), ("info", "info"), ("warning", "warn"), ("error", "error"),
                ("debug", "debug"),
            ]
            let calls = levels.allSatisfy { level, word in
                got.contains { $0.level == level && $0.text == prefix + word }
            }
            let thrown = got.contains { $0.level == "error" && $0.text.contains(prefix + "exc") }
            return calls && thrown && got.count == 6
        }
        func measured(_ got: [BrowserConsoleRow]) -> String {
            got.map { "\($0.level):\($0.text.prefix(30))" }.joined(separator: ", ")
        }
        let before = try await gather("Q8-pre-")
        checks.expect(
            complete(before, "Q8-pre-"), "Q8",
            "what the page logged before the watch shows as five level rows and one exception row",
            measured: measured(before))
        _ = try await a.step("q8live", target, timeout: .seconds(120))
        let live = try await gather("Q8-live-")
        checks.expect(
            complete(live, "Q8-live-"), "Q8",
            "what the watched page logs shows as five level rows and one exception row",
            measured: measured(live))
    }

    /// The viewport equals the sent pane size, and the person's Tab and click
    /// reach the page (a click on a link opens the next page).
    private func personInput(
        _ a: Driver, _ daemon: DaemonConnection, _ id: String, _ checks: Checks
    ) async throws {
        let page = try await a.step("p6page", timeout: .seconds(120))
        guard let target = page["target"] as? String else {
            checks.expect(false, "P6", "the agent opens the input test page", measured: "\(page)")
            return
        }
        _ = try await daemon.browserWatch(
            BrowserWatchRequest(
                runId: id, target: target, maxWidth: 1600, maxHeight: 1000, viewWidth: 800,
                viewHeight: 500, scale: 2))
        var frame: BrowserFrameRow?
        var last = "none"
        for _ in 0..<60 {
            let f = try await daemon.browserFrames(BrowserFramesRequest(runId: id, afterSeq: 0))
                .frame
            if let f { last = "\(f.target == target ? "watched" : "other") \(f.width)x\(f.height)" }
            if let f, f.target == target { frame = f }
            if let f, f.target == target, f.width == 1600 {
                break
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        let size = try await a.step("p6read", target)
        checks.expect(
            frame?.width == 1600 && (size["w"] as? Int) == 800 && (size["h"] as? Int) == 500, "P4",
            "the page's viewport equals the sent pane size, and the picture is that times the scale",
            measured: "picture \(last), "
                + "viewport \(size["w"] ?? "?")x\(size["h"] ?? "?")")
        _ = try await daemon.browserLock(BrowserLockRequest(runId: id, held: true))
        for event in ["rawKeyDown", "keyUp"] {
            var row = BrowserInputRow(target: target, kind: .key)
            row.event = event
            row.key = "Tab"
            row.code = "Tab"
            row.keyCode = 9
            _ = try await daemon.browserInput(BrowserInputRequest(runId: id, input: row))
        }
        try await Task.sleep(for: .seconds(1))
        // The lock holds the agent's reads too, so the page is read after the release.
        _ = try await daemon.browserLock(BrowserLockRequest(runId: id, held: false))
        let tabbed = try await a.step("p6read", target)
        checks.expect(
            (tabbed["active"] as? String) == "b", "P6", "the person's Tab moves the page's focus",
            measured: "active \(tabbed["active"] ?? "?")")
        // The guest maps the picture point back to CSS px by the frame's metadata.
        _ = try await daemon.browserLock(BrowserLockRequest(runId: id, held: true))
        // The link's centre in CSS px, from the page's own DOM, in the picture's pixels.
        let ratio = Double(frame?.width ?? 800) / 800
        let clickX = Int((((page["x"] as? Double) ?? 0) * ratio).rounded())
        let clickY = Int((((page["y"] as? Double) ?? 0) * ratio).rounded())
        for event in ["mousePressed", "mouseReleased"] {
            var row = BrowserInputRow(target: target, kind: .mouse)
            row.event = event
            row.x = clickX
            row.y = clickY
            row.button = "left"
            row.clickCount = 1
            _ = try await daemon.browserInput(BrowserInputRequest(runId: id, input: row))
        }
        try await Task.sleep(for: .seconds(1))
        _ = try await daemon.browserLock(BrowserLockRequest(runId: id, held: false))
        var href = ""
        for _ in 0..<20 where !href.hasPrefix("https://example.org") {
            try await Task.sleep(for: .milliseconds(500))
            href = (try await a.step("p6read", target)["href"] as? String) ?? ""
        }
        checks.expect(
            href.hasPrefix("https://example.org"), "P6",
            "the person's click on a link opens the next page",
            measured: "\(href) after a click at picture (\(clickX), \(clickY))")
    }

    /// One run's bash agent, with the CDP script written in /tmp.
    struct Driver {
        let guest: RootKit.Guest

        /// Runs one step of the script in the foreground and returns its JSON line.
        func step(
            _ name: String, _ argument: String = "", prefix: String = "",
            timeout: Duration = RunKit.promptLimit
        ) async throws -> [String: Any] {
            let line = try await guest.ask(
                "\(prefix) node /tmp/g.js \(name) \(argument) 2>&1 | grep '^G-' | tail -n 1",
                key: "G-\(name)", timeout: timeout)
            return BrowserScenario.object(line)
        }

        /// Starts a step in the background; its output goes to /tmp/g-<name>.out.
        func background(_ name: String, _ argument: String) {
            guest.run.send("node /tmp/g.js \(name) \(argument) >/tmp/g-\(name).out 2>&1 &\n")
        }

        /// Waits up to 150 s for line `G-<key>` of a background step.
        func collect(_ key: String) async throws -> [String: Any] {
            let line = try await guest.ask(
                "n=0; while ! grep -q '^G-\(key):' /tmp/g-*.out 2>/dev/null && [ $n -lt 1500 ]; "
                    + "do sleep 0.1; n=$((n+1)); done; "
                    + "echo C-\(key):$(grep -h '^G-\(key):' /tmp/g-*.out | tail -n 1 | cut -d: -f2-)",
                key: "C-\(key)", timeout: .seconds(170))
            return BrowserScenario.object(line)
        }

        /// The first root request of the run, answered "session".
        func rootSession() async throws {
            guest.start(1, "true")
            if let request = try await guest.waitOpen(seconds: 60).first {
                try await guest.answer(request, "session")
            }
            _ = try await guest.finish(1)
        }

        /// A script run as root in the background, with later root requests answered.
        func root(_ n: Int, _ script: String) async throws -> (status: String, words: String) {
            let encoded = Data(script.utf8).base64EncodedString()
            _ = try await guest.ask(
                "echo \(encoded) | base64 -d >/tmp/g-root\(n).sh; echo ROOTW:ok", key: "ROOTW")
            guest.start(n, "sh /tmp/g-root\(n).sh")
            if let more = try await guest.waitOpen(seconds: 3).first {
                try await guest.answer(more, "session")
            }
            return try await guest.finish(n)
        }
    }

    /// Starts a run with the bash loop, writes the script, and returns the agent, the run id and
    /// the project folder in the VM.
    static func startRun(_ session: HostSession, besides: Set<String>) async throws
        -> (Driver, String, String)
    {
        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let guest = RootKit.Guest(session: session, run: run)
        run.send(
            "sr() { n=$1; shift; rm -f /tmp/sr$n.rc /tmp/sr$n.out; "
                + "( sudo \"$@\" </dev/null >/tmp/sr$n.out 2>&1; echo $? >/tmp/sr$n.rc ) & }\n")
        run.send(
            "srwait() { n=0; while [ ! -s /tmp/sr$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"SR-$1:$(cat /tmp/sr$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/sr$1.out 2>/dev/null)\"; }\n")
        let project = try await guest.ask("echo SETUP:$(pwd)", key: "SETUP")
        let id = try await ContainersScenario.newRun(session, besides: besides)
        let encoded = Data(agent.utf8).base64EncodedString()
        let size = try await guest.ask(
            "echo \(encoded) | base64 -d >/tmp/g.js; echo WROTE:$(wc -c </tmp/g.js)", key: "WROTE")
        print("  G run \(id): g.js of \(size) bytes in the guest")
        return (Driver(guest: guest), id, project)
    }

    static func stop(_ session: HostSession, _ agent: Driver, _ id: String) async throws {
        let stop = try await WaveCKit.run(session, ["stop", id], timeout: .seconds(180))
        print("  G aviary stop \(id): exit \(stop.status) \(stop.err.prefix(300))")
        agent.guest.run.closeInput()
        print(
            "  G run \(id) shell ended: \(try await agent.guest.run.waitForExit(timeout: RunKit.exitLimit))"
        )
    }

    /// The JSON after `G-<name>:`; a list comes back under "list".
    static func object(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
            let value = try? JSONSerialization.jsonObject(with: data)
        else { return ["raw": text] }
        if let list = value as? [Any] { return ["list": list] }
        return (value as? [String: Any]) ?? ["raw": text]
    }

    static func flat(_ object: [String: Any]) -> String {
        object.keys.sorted().map { "\($0)=\(object[$0] ?? "")" }.joined(separator: " ").prefix(400)
            .description
    }

    /// Cookie name to placeholder, for the placeholders only.
    /// The placeholders of the cookies that outlive the browser. A session cookie (GitHub's
    /// `_gh_sess`) ends with Chromium, as in any browser, so a second run cannot have it.
    static func placeholders(_ jar: [[String: Any]]) -> [String: String] {
        var out: [String: String] = [:]
        for item in jar where item["avs"] as? Bool == true && item["session"] as? Bool != true {
            if let name = item["name"] as? String, let value = item["value"] as? String {
                out[name] = value
            }
        }
        return out
    }

    /// Names, lengths and whether each is a placeholder; never a real value.
    static func jarText(_ jar: [[String: Any]]) -> String {
        jar.isEmpty
            ? "no github.com cookie"
            : jar.map {
                "\($0["name"] ?? "?") len \($0["len"] ?? "?") "
                    + ($0["avs"] as? Bool == true
                        ? "avs"
                        : (($0["len"] as? Int) ?? 0) >= 8 && $0["httpOnly"] as? Bool != true
                            ? "plain script-set" : "plain")
                    + ($0["httpOnly"] as? Bool == true ? " httpOnly" : "")
            }.joined(separator: ", ")
    }
}
