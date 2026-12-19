import Foundation

// Spike SG-1 (docs/plans/agent-browser-tasks.md, section 2), temporary. One run with the bash
// agent in Open network mode. A guest script downloads the pinned Chrome for Testing build and
// chrome-devtools-mcp through the gateway, installs the libraries Chromium needs, makes the
// `browser` user, puts the run CA into its NSS database, then two Node scripts measure the
// browser over the debugging pipe and drive the MCP server over a local debugging port.

/// `sg1-browser`: Chromium, screencast and chrome-devtools-mcp in a run's VM.
struct BrowserSpikeScenario: HostScenario {
    let info = ScenarioInfo(
        name: "sg1-browser", task: 0, boots: true,
        summary: "Spike SG-1: Chromium over the debugging pipe, screencast, codecs, pop-ups, "
            + "the run CA in NSS and chrome-devtools-mcp in a run (temporary)",
        steps: RunKit.steps + [
            "Start a run with a bash agent in Open network mode; answer root session",
            "Download and check Chromium and chrome-devtools-mcp; install libraries",
            "Make the browser user and its NSS database with the run CA",
            "Measure start, memory, screencast, codecs and a pop-up over the pipe",
            "Drive chrome-devtools-mcp: navigate, snapshot, click",
            "Print the hosts the gateway recorded for the run",
            RunKit.end,
        ],
        downloads: "Chrome for Testing 161 (211 MB), chrome-devtools-mcp 1.17.0, Ubuntu "
            + "libraries, in the VM through the gateway",
        vmBoots: "1 run after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    private static let scriptLimit = Duration.seconds(25 * 60)

    static let chromeURL =
        "https://storage.googleapis.com/chrome-for-testing-public/161.0.8219.4/linux-arm64/chrome-linux-arm64.zip"
    static let chromeSHA = "bf01cb7c4e50570e919d53017cd5f546c65879fe7c68ff84698ef836b2944174"
    static let mcpURL =
        "https://registry.npmjs.org/chrome-devtools-mcp/-/chrome-devtools-mcp-1.17.0.tgz"
    static let mcpSHA = "c1d739dbc1b3345bde4085cce6d91ed4de4c77cc080d0201967eed941bd9a003"

    static let shell = #"""
        #!/bin/bash
        rec() { l=$1; n=$2; shift 2; out=$("$@" 2>&1 </dev/null); rc=$?
          echo "SG1 $l: rc=$rc ($*)"
          printf '%s\n' "$out" | tail -n "$n" | sed "s|^|SG1 $l:   |"
          return $rc; }
        echo "SG1 0: start $(date -u +%FT%TZ) $(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r) user $(id -un)"
        NODE=$(command -v node); echo "SG1 0: node $NODE $($NODE --version 2>&1)"
        echo "SG1 0: disk $(df -h / | tail -1)"
        echo "SG1 0: mem $(free -m | awk '/Mem:/{print $2" MB total, "$7" MB available"}')"
        t=$(date +%s); rec 1-curl 2 curl -sSfL -o /tmp/chrome.zip "$CHROME_URL"; echo "SG1 1-time: $(( $(date +%s)-t )) s"
        rec 1-sha 1 sh -c "echo '$CHROME_SHA  /tmp/chrome.zip' | sha256sum -c -"
        rec 1-mcp 1 curl -sSfL -o /tmp/cdmcp.tgz "$MCP_URL"
        rec 1-mcp-sha 1 sh -c "echo '$MCP_SHA  /tmp/cdmcp.tgz' | sha256sum -c -"
        rec 2-apt-update 2 sudo apt-get update
        rec 2-tools 2 sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends unzip libnss3-tools
        rec 2-extract 2 sudo unzip -q -o /tmp/chrome.zip -d /opt
        C=/opt/chrome-linux-arm64/chrome
        rec 2-files 4 sh -c "ls /opt/chrome-linux-arm64 | tr '\n' ' '; du -sh /opt/chrome-linux-arm64"
        echo "SG1 2-missing-before: $(ldd $C | grep 'not found' | awk '{print $1}' | tr '\n' ' ')"
        [ -f /opt/chrome-linux-arm64/deb.deps ] && echo "SG1 2-deb.deps: $(tr '\n' ' ' </opt/chrome-linux-arm64/deb.deps)"
        PKGS="libnss3 libnspr4 libatk1.0-0t64 libatk-bridge2.0-0t64 libcups2t64 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1 libpango-1.0-0 libcairo2 libasound2t64 libdrm2 libx11-xcb1 libxcb1 libxext6 libdbus-1-3 libexpat1 libglib2.0-0t64 libatspi2.0-0t64 fonts-liberation fonts-noto-color-emoji"
        L=""; for p in $PKGS; do if apt-cache show "$p" >/dev/null 2>&1; then L="$L $p"; elif apt-cache show "${p%t64}" >/dev/null 2>&1; then L="$L ${p%t64}"; else echo "SG1 2-nopkg: $p"; fi; done
        before=$(df --output=used -k / | tail -1)
        rec 2-deps 3 sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $L
        echo "SG1 2-deps-size: $(( ($(df --output=used -k / | tail -1)-before)/1024 )) MB for:$L"
        echo "SG1 2-missing-after: $(ldd $C | grep 'not found' | awk '{print $1}' | tr '\n' ' ')"
        rec 3-user 2 sudo useradd -u 1001 -U -G agent -d /var/lib/aviary-browser -M -s /usr/sbin/nologin browser
        rec 3-dir 2 sudo install -d -o browser -g browser -m 0750 /var/lib/aviary-browser /var/lib/aviary-browser/.pki /var/lib/aviary-browser/.pki/nssdb
        rec 3-id 1 id browser
        rec 4-ca-files 6 sh -c 'ls -la /usr/local/share/ca-certificates/ 2>&1; grep -c BEGIN /etc/ssl/certs/ca-certificates.crt'
        mkdir -p /tmp/sg1ca
        awk 'BEGIN{n=0} /BEGIN CERT/{n++} {print > ("/tmp/sg1ca/c" n ".pem")}' /etc/ssl/certs/ca-certificates.crt
        for f in /tmp/sg1ca/c*.pem; do s=$(openssl x509 -noout -subject -in "$f" 2>/dev/null); case "$s" in *viary*) echo "SG1 4-ca-subject: $s"; cp "$f" /tmp/runca.pem;; esac; done
        chmod 644 /tmp/runca.pem 2>/dev/null
        for v in NODE_EXTRA_CA_CERTS SSL_CERT_FILE; do echo "SG1 4-env: $v=${!v}"; done
        rec 4-sysctl 4 sh -c 'sysctl kernel.apparmor_restrict_unprivileged_userns kernel.unprivileged_userns_clone 2>&1; aa-enabled 2>&1'
        rec 4-nss-init 2 sudo -u browser certutil -d sql:/var/lib/aviary-browser/.pki/nssdb -N --empty-password
        rec 4-nss-add 2 sudo -u browser certutil -d sql:/var/lib/aviary-browser/.pki/nssdb -A -t C,, -n aviary-run -i /tmp/runca.pem
        rec 4-nss-list 4 sudo -u browser certutil -d sql:/var/lib/aviary-browser/.pki/nssdb -L
        tryc() { l=$1; h=$2; shift 2; out=$(sudo -u browser env HOME=$h timeout 60 $C --headless=new --no-first-run --user-data-dir=/tmp/sg1p$l "$@" --dump-dom https://example.com/ 2>/tmp/sg1err$l </dev/null); rc=$?
          echo "SG1 4-try-$l: rc=$rc home $h flags: $* title: $(printf '%s' "$out" | grep -o '<title>[^<]*' | head -1)"
          grep -vE 'cpufreq|Fontconfig|dbus|^\s*$' /tmp/sg1err$l | tail -n 3 | cut -c1-200 | sed "s|^|SG1 4-try-$l:   |"; return $rc; }
        B=/var/lib/aviary-browser
        tryc a $B
        printf '%s\n' 'abi <abi/4.0>,' 'include <tunables/global>' 'profile aviary-chrome /opt/chrome-linux-arm64/chrome flags=(unconfined) {' '  userns,' '  include if exists <local/aviary-chrome>' '}' | sudo tee /etc/apparmor.d/aviary-chrome >/dev/null
        rec 4-apparmor 3 sudo apparmor_parser -r /etc/apparmor.d/aviary-chrome
        tryc b $B
        rec 4-policy-path 4 sh -c "strings /opt/chrome-linux-arm64/chrome | grep -E '^/etc/(opt|chromium)[a-z_/]*policies' | sort -u"
        sudo mkdir -p /etc/opt/chrome_for_testing/policies/managed
        echo '{"EncryptedClientHelloEnabled": false}' | sudo tee /etc/opt/chrome_for_testing/policies/managed/aviary.json >/dev/null
        EXTRA=""
        tryc c $B
        sudo install -d -o browser -g browser /tmp/sg1home
        tryc d /tmp/sg1home
        rec 4-home-nss 2 sh -c 'ls -la /tmp/sg1home/.pki/nssdb 2>&1 | head -3'
        rec 5-cdp 40 sudo -u browser env HOME=/var/lib/aviary-browser SG1_EXTRA="$EXTRA" timeout 300 $NODE /tmp/sg1-cdp.js $C
        sudo mkdir -p /opt/cdmcp && sudo tar -xzf /tmp/cdmcp.tgz -C /opt/cdmcp
        sudo -u browser env HOME=/var/lib/aviary-browser $C --headless=new $EXTRA --remote-debugging-port=9222 --user-data-dir=/var/lib/aviary-browser/p2 --no-first-run --password-store=basic about:blank >/tmp/sg1c2.log 2>&1 &
        sleep 5
        rec 6-port 3 sh -c 'curl -s http://127.0.0.1:9222/json/version | head -c 300; tail -n 3 /tmp/sg1c2.log | cut -c1-200'
        rec 6-mcp 30 timeout 240 $NODE /tmp/sg1-mcp.js /opt/cdmcp/package/out/Default/gen/src/bin/chrome-devtools-mcp.js
        sudo pkill -u browser
        echo "SG1 END: $(date -u +%FT%TZ)"
        """#

    static let cdp = #"""
        const {spawn, execSync} = require('child_process');
        const t0 = Date.now();
        const log = (k, v) => console.log(`SG1 ${k}: ${typeof v === 'string' ? v : JSON.stringify(v)}`);
        const flags = ['--headless=new', '--remote-debugging-pipe', '--user-data-dir=/var/lib/aviary-browser/profile',
          '--disable-quic', '--no-first-run', '--no-default-browser-check', '--password-store=basic',
          '--disable-background-networking', '--disable-sync', '--metrics-recording-only', '--hide-scrollbars',
          '--window-size=1280,800'].concat((process.env.SG1_EXTRA || '').split(' ').filter(Boolean));
        const ch = spawn(process.argv[2], flags, {stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe']});
        let errTail = ''; ch.stderr.on('data', d => { errTail = (errTail + d).slice(-2000); });
        const out = ch.stdio[3], inp = ch.stdio[4];
        const die = w => e => { log('5-FAIL', w + ' ' + e.message + ' stderr: ' + errTail.slice(-600).replace(/\n/g, ' | ')); process.exit(1); };
        out.on('error', die('pipe out')); inp.on('error', die('pipe in'));
        ch.on('exit', (c, sig) => log('5-chrome-exit', `code ${c} signal ${sig}`));
        let id = 0; const pending = new Map(); const listeners = [];
        let buf = Buffer.alloc(0);
        inp.on('data', d => {
          buf = Buffer.concat([buf, d]); let i;
          while ((i = buf.indexOf(0)) >= 0) {
            const m = JSON.parse(buf.slice(0, i).toString()); buf = buf.slice(i + 1);
            if (m.id && pending.has(m.id)) { const p = pending.get(m.id); pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); }
            else listeners.slice().forEach(f => f(m));
          }
        });
        function send(method, params = {}, sessionId) {
          const i = ++id; const msg = {id: i, method, params}; if (sessionId) msg.sessionId = sessionId;
          out.write(JSON.stringify(msg) + '\0');
          return new Promise((res, rej) => { pending.set(i, {res, rej}); setTimeout(() => { if (pending.has(i)) { pending.delete(i); rej(new Error('timeout ' + method)); } }, 30000); });
        }
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        function waitEvent(pred, ms) {
          return new Promise(res => {
            const f = m => { if (pred(m)) { listeners.splice(listeners.indexOf(f), 1); res(m); } };
            listeners.push(f);
            setTimeout(() => { const k = listeners.indexOf(f); if (k >= 0) { listeners.splice(k, 1); res(null); } }, ms);
          });
        }
        async function open(url) {
          const {targetId} = await send('Target.createTarget', {url: 'about:blank'});
          const {sessionId} = await send('Target.attachToTarget', {targetId, flatten: true});
          await send('Page.enable', {}, sessionId); await send('Runtime.enable', {}, sessionId);
          const load = waitEvent(m => m.sessionId === sessionId && m.method === 'Page.loadEventFired', 20000);
          await send('Page.navigate', {url}, sessionId); await load;
          return {targetId, sessionId};
        }
        async function evalIn(s, expr, userGesture = false) {
          const r = await send('Runtime.evaluate', {expression: expr, returnByValue: true, awaitPromise: true, userGesture}, s);
          return r.result.value;
        }
        function rss() { try { return execSync("ps -u browser -o rss= | awk '{s+=$1} END {print int(s/1024)}'").toString().trim() + ' MB'; } catch (e) { return 'n/a'; } }
        (async () => {
          const v = await send('Browser.getVersion');
          log('5a-start', `${Date.now() - t0} ms ${v.product}`); log('5a-rss-empty', rss());
          await send('Target.setDiscoverTargets', {discover: true});
          const sites = ['https://example.com/', 'https://www.wikipedia.org/', 'https://github.com/', 'https://news.ycombinator.com/', 'https://iraven.io/'];
          const tabs = [];
          for (const u of sites) {
            const t1 = Date.now();
            try { const t = await open(u); tabs.push(t); log('5b-load', `${u} ${Date.now() - t1} ms ` + await evalIn(t.sessionId, 'JSON.stringify({t: document.title.slice(0, 50), h: location.href.slice(0, 60)})')); }
            catch (e) { log('5b-load', `${u} FAIL ${e.message}`); }
          }
          await sleep(3000); log('5b-rss-5tabs', rss());
          if (tabs[0]) log('5c-codecs', await evalIn(tabs[0].sessionId, `JSON.stringify(Object.fromEntries(['video/mp4; codecs="avc1.42E01E"', 'video/mp4; codecs="hvc1.1.6.L93.B0"', 'video/webm; codecs="vp8"', 'video/webm; codecs="vp9"', 'video/mp4; codecs="av01.0.05M.08"', 'audio/mp4; codecs="mp4a.40.2"', 'audio/mpeg', 'audio/webm; codecs="opus"'].map(t => [t, document.createElement('video').canPlayType(t) + '/' + (window.MediaSource ? MediaSource.isTypeSupported(t) : 'nomse')])))`));
          const anim = 'data:text/html,' + encodeURIComponent('<style>body{margin:0}div{width:200px;height:200px;background:red;animation:a 1s linear infinite}@keyframes a{from{transform:translateX(0)}to{transform:translateX(1000px)}}</style><div></div>');
          const s = await open(anim); let frames = 0, bytes = 0;
          listeners.push(m => { if (m.sessionId === s.sessionId && m.method === 'Page.screencastFrame') { frames++; bytes += m.params.data.length * 3 / 4; send('Page.screencastFrameAck', {sessionId: m.params.sessionId}, s.sessionId).catch(() => {}); } });
          await send('Page.startScreencast', {format: 'jpeg', quality: 60, maxWidth: 1280, maxHeight: 800, everyNthFrame: 1}, s.sessionId);
          await sleep(5000); await send('Page.stopScreencast', {}, s.sessionId);
          log('5d-screencast', `${(frames / 5).toFixed(1)} fps, ${frames ? Math.round(bytes / frames / 1024) : 0} KB per frame, 1280x800 q60, CSS animation`);
          const pop = waitEvent(m => m.method === 'Target.targetCreated' && m.params.targetInfo.type === 'page' && m.params.targetInfo.openerId, 10000);
          await evalIn(s.sessionId, "window.open('https://example.org/', 'signin', 'popup,width=500,height=600'); 'ok'", true);
          const pm = await pop;
          log('5e-popup', pm ? `targetCreated openerId ${pm.params.targetInfo.openerId === s.targetId ? 'is the opener tab' : pm.params.targetInfo.openerId} url ${pm.params.targetInfo.url}` : 'no targetCreated with openerId');
          const tl = await send('Target.getTargets');
          log('5f-pages', tl.targetInfos.filter(t => t.type === 'page').length + ' pages, ids ' + tl.targetInfos.filter(t => t.type === 'page').map(t => t.targetId.slice(0, 8)).join(','));
          await send('Browser.close').catch(() => {});
          await sleep(1000); log('5-end', `${Date.now() - t0} ms`); process.exit(0);
        })().catch(e => { log('5-FAIL', e.message + ' stderr: ' + errTail.slice(-500)); try { ch.kill(); } catch (x) {} process.exit(1); });
        """#

    static let mcp = #"""
        const {spawn} = require('child_process'); const http = require('http');
        const log = (k, v) => console.log(`SG1 ${k}: ${v}`);
        const p = spawn(process.execPath, [process.argv[2], '--browserUrl', 'http://127.0.0.1:9222'], {stdio: ['pipe', 'pipe', 'pipe']});
        let err = ''; p.stderr.on('data', d => { err = (err + d).slice(-1500); });
        let buf = ''; const pend = new Map(); let id = 0;
        p.stdout.on('data', d => {
          buf += d; let i;
          while ((i = buf.indexOf('\n')) >= 0) {
            const line = buf.slice(0, i); buf = buf.slice(i + 1); if (!line.trim()) continue;
            let m; try { m = JSON.parse(line); } catch (e) { continue; }
            if (m.id && pend.has(m.id)) { pend.get(m.id)(m); pend.delete(m.id); }
          }
        });
        const rpc = (method, params) => new Promise((res, rej) => { const i = ++id; pend.set(i, res); p.stdin.write(JSON.stringify({jsonrpc: '2.0', id: i, method, params}) + '\n'); setTimeout(() => { if (pend.has(i)) { pend.delete(i); rej(new Error('timeout ' + method)); } }, 60000); });
        const notify = (method, params) => p.stdin.write(JSON.stringify({jsonrpc: '2.0', method, params}) + '\n');
        const text = r => r.error ? JSON.stringify(r.error) : (r.result && r.result.content || []).map(c => c.text || '').join('\n');
        const flat = (s, n) => s.slice(0, n).replace(/\n/g, ' | ');
        const list = () => new Promise(r => http.get('http://127.0.0.1:9222/json/list', res => { let b = ''; res.on('data', d => b += d); res.on('end', () => r(JSON.parse(b))); }).on('error', e => r([{type: 'page', id: 'ERROR ' + e.message, url: ''}])));
        (async () => {
          const init = await rpc('initialize', {protocolVersion: '2025-06-18', capabilities: {}, clientInfo: {name: 'sg1', version: '0'}});
          log('6a-init', JSON.stringify(init.result ? init.result.serverInfo : init.error));
          notify('notifications/initialized', {});
          const tools = await rpc('tools/list', {}); const all = tools.result.tools || [];
          log('6a-tools', all.map(t => t.name).join(','));
          const navTool = all.find(t => t.name === 'navigate_page');
          log('6a-navigate-schema', navTool ? JSON.stringify(navTool.inputSchema.properties) .slice(0, 300) : 'none');
          const pages = text(await rpc('tools/call', {name: 'list_pages', arguments: {}}));
          log('6b-pages', flat(pages, 200));
          const pm = pages.match(/(\d+):/); const pageId = pm ? Number(pm[1]) : 0;
          log('6b-navigate', flat(text(await rpc('tools/call', {name: 'navigate_page', arguments: {pageId, type: 'url', url: 'https://example.com/'}})), 300));
          const st = text(await rpc('tools/call', {name: 'take_snapshot', arguments: {pageId}}));
          log('6c-snapshot', flat(st, 400));
          const m = st.match(/uid=(\S+) link/);
          if (m) log('6d-click', flat(text(await rpc('tools/call', {name: 'click', arguments: {pageId, uid: m[1]}})), 300));
          else log('6d-click', 'no link uid in the snapshot');
          const l = await list();
          log('6e-json-list', l.filter(t => t.type === 'page').map(t => t.id.slice(0, 8) + ' ' + t.url.slice(0, 60)).join(' ; '));
          p.kill(); log('6-end', 'ok'); process.exit(0);
        })().catch(e => { log('6-FAIL', e.message + ' stderr ' + flat(err.slice(-600), 600)); p.kill(); process.exit(1); });
        """#

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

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
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")

        guest.start(1, "true")
        let request = try await RootKit.expectRequest(guest, checks, containing: "true")
        try await guest.answer(request, "session")
        let granted = try await guest.finish(1)
        checks.expect(
            granted.status == "0", "SG1", "sudo true runs after the answer session",
            measured: "\(granted.status) \(granted.words)")

        let files = [("sg1.sh", Self.shell), ("sg1-cdp.js", Self.cdp), ("sg1-mcp.js", Self.mcp)]
        for (name, body) in files {
            let encoded = Data(body.utf8).base64EncodedString()
            let size = try await guest.ask(
                "echo \(encoded) | base64 -d >/tmp/\(name); chmod 644 /tmp/\(name); "
                    + "echo WROTE:$(wc -c </tmp/\(name))",
                key: "WROTE")
            print("  info SG1: \(name) of \(size) bytes in the guest")
        }
        let mark = run.bytes.count
        run.send(
            "CHROME_URL=\(Self.chromeURL) CHROME_SHA=\(Self.chromeSHA) MCP_URL=\(Self.mcpURL) "
                + "MCP_SHA=\(Self.mcpSHA) bash /tmp/sg1.sh </dev/null 2>&1; echo SG1-EXIT:$?\n")
        let began = ContinuousClock.now
        var ended = false
        var answered = 0
        while ContinuousClock.now - began < Self.scriptLimit, run.exited == nil {
            if run.text(after: mark).contains("SG1-EXIT:") {
                ended = true
                break
            }
            if let more = try await guest.open().first {
                try await guest.answer(more, "session")
                answered += 1
                print("  info SG1: answered a later root request: \(more.reason)")
            }
            try await Task.sleep(for: .seconds(2))
        }
        let seconds = (ContinuousClock.now - began) / .seconds(1)
        let output = run.text(after: mark)
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.hasPrefix("SG1") }
        print("  SG1 lines (\(lines.count), \(Int(seconds)) s, later root answers \(answered)):")
        for line in lines { print("    \(line)") }
        checks.expect(
            ended && lines.contains { $0.hasPrefix("SG1 END:") }, "SG1",
            "the SG-1 script ran to its end",
            measured: ended ? "ended after \(Int(seconds)) s" : String(output.suffix(600)))

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")

        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "|", database,
                "SELECT coalesce(json_extract(attrs,'$.host'),''), "
                    + "coalesce(json_extract(attrs,'$.status'),''), kind "
                    + "FROM events WHERE kind IN ('net','blocked') ORDER BY ts, id;",
            ])
        let records = rows.output.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        }.filter { $0.count == 3 }
        let seen = Dictionary(grouping: records, by: { "\($0[2]) \($0[0]) \($0[1])" })
            .mapValues(\.count).sorted { $0.key < $1.key }
        let reasons = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", database,
                "SELECT attrs FROM events WHERE kind='blocked' AND attrs LIKE '%example.com%' LIMIT 2;",
            ])
        print("  blocked example.com attrs: \(reasons.output.prefix(800))")
        print("  gateway records (kind host status: count), \(records.count) in all:")
        for (key, count) in seen { print("    \(key): \(count)") }

        try checks.finish()
    }
}
