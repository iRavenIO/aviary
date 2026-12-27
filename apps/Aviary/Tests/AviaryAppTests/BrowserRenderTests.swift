import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Agent browser stage: renders every screen the stage changed, in both colour schemes, to
/// `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by a
/// person. The Browser tab holds a layer-backed `NSView` for the page picture, which
/// `ImageRenderer` cannot draw, so that tab is drawn through a hosting view in an off-screen
/// window. A fake client stands in for the daemon.
@MainActor @Suite struct BrowserRenderTests {
    /// A daemon stand-in: a state to return, one picture, and answers that do nothing.
    final class FakeBrowser: RunBrowserClient, BrowserSignInsClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _state: BrowserStateReply
        private let jpeg: Data

        init(state: BrowserStateReply, jpeg: Data) {
            _state = state
            self.jpeg = jpeg
        }

        var state: BrowserStateReply {
            get { lock.withLock { _state } }
            set { lock.withLock { _state = newValue } }
        }

        /// True: the first read never answers, as while the VM's browser starts.
        var hang = false
        /// True: every read fails, as when the daemon does not answer.
        var fails = false

        func browserState(_ request: BrowserStateRequest) async throws -> BrowserStateReply {
            if hang { try await Task.sleep(for: .seconds(3600)) }
            if fails { throw CancellationError() }
            return state
        }
        func browserFrames(_ request: BrowserFramesRequest) async throws -> BrowserFramesReply {
            let target = state.agentTarget
            return BrowserFramesReply(
                runId: request.runId,
                frame: BrowserFrameRow(seq: 1, target: target, width: 800, height: 480, jpeg: jpeg))
        }
        func browserWatch(_ request: BrowserWatchRequest) async throws -> BrowserDoneReply {
            BrowserDoneReply(runId: request.runId)
        }
        func browserInput(_ request: BrowserInputRequest) async throws -> BrowserDoneReply {
            BrowserDoneReply(runId: request.runId)
        }
        func browserAction(_ request: BrowserActionRequest) async throws -> BrowserDoneReply {
            BrowserDoneReply(runId: request.runId)
        }
        func browserDialogAnswer(_ request: BrowserDialogAnswerRequest) async throws
            -> BrowserDoneReply
        { BrowserDoneReply(runId: request.runId) }
        func browserFileChooserAnswer(_ request: BrowserFileChooserAnswerRequest) async throws
            -> BrowserDoneReply
        { BrowserDoneReply(runId: request.runId) }
        func browserAuthAnswer(_ request: BrowserAuthAnswerRequest) async throws
            -> BrowserDoneReply
        { BrowserDoneReply(runId: request.runId) }
        func browserLock(_ request: BrowserLockRequest) async throws -> BrowserDoneReply {
            BrowserDoneReply(runId: request.runId)
        }
        func browserSecret(_ request: BrowserSecretRequest) async throws -> BrowserDoneReply {
            BrowserDoneReply(runId: request.runId)
        }

        func browserSignIns(_ request: BrowserSignInsRequest) async throws -> BrowserSignInsReply {
            let now = Date().timeIntervalSince1970
            return BrowserSignInsReply(
                entries: [
                    BrowserSignInEntry(
                        scope: "all", site: "github.com", cookies: 4, passwords: 1,
                        lastUsed: now - 3600),
                    BrowserSignInEntry(
                        scope: "all", site: "example.org", cookies: 2, passwords: 0,
                        lastUsed: now - 7200),
                    BrowserSignInEntry(
                        scope: "project-0123456789abcdef", site: "app.example.com", cookies: 6,
                        passwords: 1, lastUsed: now - 86400, folder: "/Users/preview/Sites/aviary"),
                    BrowserSignInEntry(
                        scope: "project-0123456789abcdef", site: "docs.example.com", cookies: 1,
                        passwords: 0, lastUsed: now - 86400),
                ],
                keep: BrowserKeepTimes(projectDays: 30, allDays: 7))
        }
        func browserSignInsRemove(_ request: BrowserSignInsRemoveRequest) async throws
            -> BrowserSignInsRemoveReply
        { BrowserSignInsRemoveReply(removed: 0) }
    }

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func write(_ png: Data, name: String, scheme: ColorScheme) throws {
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// For views made of plain SwiftUI.
    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900, height: CGFloat = 900
    ) throws {
        let framed = view.frame(width: width, height: height).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        try write(
            try #require(rep.representation(using: .png, properties: [:])), name: name,
            scheme: scheme)
    }

    /// For the Browser tab: draws real views, so the page picture shows.
    private func renderHosted<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900, height: CGFloat = 620
    ) async throws {
        let framed = view.frame(width: width, height: height)
            .environment(\.avLoadingDelay, 0).environment(\.colorScheme, scheme)
        let hosting = NSHostingView(rootView: framed)
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.frame = frame
        let window = NSWindow(
            contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try write(
            try #require(rep.representation(using: .png, properties: [:])), name: name,
            scheme: scheme)
    }

    // MARK: The Browser tab

    /// A simple page picture, drawn in code.
    private static func pageJPEG() throws -> Data {
        let size = NSSize(width: 800, height: 480)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(calibratedRed: 0.2, green: 0.35, blue: 0.75, alpha: 1).setFill()
        NSRect(x: 0, y: 420, width: 800, height: 60).fill()
        NSColor(calibratedWhite: 0.85, alpha: 1).setFill()
        for row in 0..<5 {
            NSRect(x: 40, y: 360 - CGFloat(row) * 60, width: 520, height: 28).fill()
        }
        NSColor(calibratedRed: 0.9, green: 0.45, blue: 0.2, alpha: 1).setFill()
        NSRect(x: 600, y: 300, width: 160, height: 100).fill()
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        return try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]))
    }

    private static func tabs() -> [BrowserTabRow] {
        [
            BrowserTabRow(
                id: "t1", title: "Sign in", url: "https://app.example.com/login", loading: false,
                openerId: ""),
            BrowserTabRow(
                id: "t2", title: "Docs", url: "https://docs.example.com/start", loading: false,
                openerId: ""),
            BrowserTabRow(
                id: "t3", title: "Report", url: "https://example.org/report", loading: true,
                openerId: ""),
        ]
    }

    static func baseState(_ change: (inout BrowserStateReply) -> Void = { _ in })
        -> BrowserStateReply
    {
        var state = BrowserStateReply(
            runId: "r1", supported: true, connected: true, tabs: tabs(), agentTarget: "t1",
            viewed: "t1", frameSeq: 1)
        change(&state)
        return state
    }

    private func makeModel(_ client: FakeBrowser) async throws -> RunBrowserModel {
        let model = RunBrowserModel(
            client: client, runId: "r1", runActive: true, interval: 3600,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        model.setViewSize(CGSize(width: 800, height: 400))
        model.show()
        for _ in 0..<200 where model.image == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(model.image != nil)
        return model
    }

    /// Builds the model in `state`, lets `setup` move it to the screen wanted, draws it in both
    /// colour schemes and stops it.
    private func browser(
        _ name: String, state: BrowserStateReply = baseState(), runActive: Bool = true,
        setup: (RunBrowserModel, FakeBrowser) async throws -> Void = { _, _ in }
    ) async throws {
        let client = FakeBrowser(state: state, jpeg: try Self.pageJPEG())
        let model = try await makeModel(client)
        try await setup(model, client)
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            try await renderHosted(
                RunBrowserTab(model: model, runActive: runActive).padding(12)
                    .background(Color.av.bgWindow),
                name: name, scheme: scheme)
        }
        model.hide()
    }

    @Test func live() async throws {
        try await browser("t9-browser-live")
    }

    @Test func takeControl() async throws {
        try await browser(
            "t9-browser-take-control", state: Self.baseState { $0.locked = true }
        ) { model, _ in
            await model.takeControl()
            #expect(model.held)
        }
    }

    @Test func controlLost() async throws {
        try await browser(
            "t9-browser-control-lost", state: Self.baseState { $0.locked = true }
        ) { model, client in
            await model.takeControl()
            client.state = Self.baseState { $0.locked = false }
            await model.refreshState()
            #expect(model.controlNote != nil)
        }
    }

    @Test func secretTyping() async throws {
        let focus = BrowserFocusRow(
            target: "t1", kind: .secret, autocomplete: "current-password",
            host: "app.example.com")
        try await browser(
            "t9-browser-secret-typing",
            state: Self.baseState {
                $0.locked = true
                $0.focus = focus
            }
        ) { model, _ in
            // The person types in the page's own field; no bar shows.
            await model.takeControl()
            for (code, letter) in [UInt16(0), 1, 2, 3, 4, 5].enumerated() {
                model.key(
                    BrowserKeyMap.Press(macKeyCode: letter, characters: String(code)), down: true)
            }
            await model.settle()
            #expect(model.secretTypingCount == 6)
        }
    }

    @Test func dialog() async throws {
        try await browser(
            "t9-browser-dialog",
            state: Self.baseState {
                $0.dialog = BrowserDialogRow(
                    target: "t1", id: "d1", dialogType: .confirm,
                    message: "Delete this draft? This cannot be undone.", defaultPrompt: "")
            })
    }

    @Test func fileChooser() async throws {
        try await browser(
            "t9-browser-file-chooser",
            state: Self.baseState {
                $0.fileChooser = BrowserFileChooserRow(
                    target: "t1", id: "f1", multiple: true, accept: ".pdf,.png")
            })
    }

    @Test func signIn() async throws {
        try await browser(
            "t9-browser-sign-in",
            state: Self.baseState {
                $0.auth = BrowserAuthRow(
                    target: "t1", id: "a1", host: "app.example.com", realm: "Staging",
                    scheme: "basic")
            })
    }

    @Test func agentAnswered() async throws {
        try await browser(
            "t9-browser-agent-answered",
            state: Self.baseState {
                $0.dialog = BrowserDialogRow(
                    target: "t1", id: "d1", dialogType: .confirm, message: "Leave this page?",
                    defaultPrompt: "")
            }
        ) { model, client in
            // The first read showed the dialog; the agent answers it, and the next read has none.
            await model.refreshState()
            client.state = Self.baseState()
            await model.refreshState()
            #expect(model.promptNote != nil)
        }
    }

    // MARK: Every width

    /// The width of the tab in a window of 900, 1024, 1280 and 1600 pt, with the sidebar, the
    /// list of runs and, from 1180, the right panel open. `least` is the least the page gives.
    private static let tabWidths: [(name: String, width: CGFloat)] = {
        let sides = RunsLayout.sideColumnWidth + 1 + 2 * Tokens.Spacing.l + Tokens.Spacing.l
        let panel = Tokens.Panel.width + 1
        return [
            ("900", 900 - SidebarLayout.railWidth - sides),
            ("1024", 1024 - SidebarLayout.fullWidth - sides),
            ("1280", 1280 - SidebarLayout.fullWidth - sides - panel),
            ("1600", 1600 - SidebarLayout.fullWidth - sides - panel),
            ("least", Tokens.Panel.leastTabWidth),
        ]
    }()

    /// Every word half as long again.
    private static let longWords = BrowserWords { text in
        text + String(repeating: "mnoa ", count: text.count / 10 + 1).prefix(text.count / 2 + 1)
    }

    /// The tab at each width, with words as they are and longer ones. `height` is the place it
    /// gets in a window of 600 pt.
    private func atEveryWidth(
        _ name: String, state: BrowserStateReply, height: CGFloat = 420, scheme: ColorScheme,
        setup: (RunBrowserModel) async throws -> Void = { _ in }
    ) async throws {
        let model = try await makeModel(FakeBrowser(state: state, jpeg: try Self.pageJPEG()))
        try await setup(model)
        for (window, width) in Self.tabWidths {
            for long in [false, true] {
                try await renderHosted(
                    RunBrowserTab(model: model, runActive: true)
                        .environment(\.browserWords, long ? Self.longWords : BrowserWords())
                        .background(Color.av.bgWindow),
                    name: "t9-\(name)-\(window)\(long ? "-long" : "")", scheme: scheme,
                    width: width, height: height)
            }
        }
        model.hide()
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widthsAgent(scheme: ColorScheme) async throws {
        try await atEveryWidth("w-agent", state: Self.baseState(), scheme: scheme)
    }

    /// The person holds the browser of a page made in the VM, which fills the tool row most.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widthsPerson(scheme: ColorScheme) async throws {
        try await atEveryWidth(
            "w-person",
            state: Self.baseState {
                $0.locked = true
                $0.tabs[0].url = "http://localhost:3000/login"
            }, scheme: scheme
        ) { model in
            await model.takeControl()
            #expect(model.madeInVM && model.held)
        }
    }

    /// The person looks at another tab than the agent; the highest question lies over the page.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widthsChooser(scheme: ColorScheme) async throws {
        try await atEveryWidth(
            "w-chooser",
            state: Self.baseState {
                $0.fileChooser = BrowserFileChooserRow(
                    target: "t2", id: "f1", multiple: true, accept: ".pdf,.png")
            }, scheme: scheme
        ) { $0.pick("t2") }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widthsSignIn(scheme: ColorScheme) async throws {
        try await atEveryWidth(
            "w-signin",
            state: Self.baseState {
                $0.auth = BrowserAuthRow(
                    target: "t1", id: "a1",
                    host: "accounts.staging.a-long-company-name.example.com", realm: "Staging",
                    scheme: "basic")
            }, scheme: scheme)
    }

    /// The most tabs, the agent in the last one, and the warning that Protected is off.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widthsManyTabs(scheme: ColorScheme) async throws {
        let many = (1...20).map {
            BrowserTabRow(
                id: "t\($0)", title: "Page number \($0)", url: "https://example.com/\($0)",
                loading: false, openerId: "")
        }
        try await atEveryWidth(
            "w-tabs",
            state: Self.baseState {
                $0.tabs = many
                $0.agentTarget = "t20"
            }, scheme: scheme
        ) { model in
            model.isProtected = false
            #expect(model.protectionWarning != nil && !model.canOpenTab)
        }
    }

    // MARK: Who holds the browser

    @Test func theHolderFollowsTheLock() {
        #expect(BrowserHolder(canAct: true, paused: false) == .agent)
        #expect(BrowserHolder(canAct: true, paused: true) == .person)
        // A run that ended has no browser to hold, whatever the last lock said.
        #expect(BrowserHolder(canAct: false, paused: true) == .nobody)
        #expect(BrowserHolder(canAct: false, paused: false) == .nobody)
        let all = [BrowserHolder.agent, .person, .nobody]
        #expect(Set(all.map(\.word)).count == 3 && Set(all.map(\.symbol)).count == 3)
    }

    @Test func theAnswerOfAPageDialogSaysWhatItDoes() {
        let words = BrowserDialogType.allCases.map(RunBrowserTab.acceptWord)
        #expect(words == ["Close", "Accept", "Send the answer", "Leave the page"])
    }

    @Test func prompt() async throws {
        try await browser(
            "t9-browser-prompt",
            state: Self.baseState {
                $0.dialog = BrowserDialogRow(
                    target: "t1", id: "d1", dialogType: .prompt,
                    message: "Name this report", defaultPrompt: "Report of today")
            })
    }

    // MARK: Downloads, and a tab with nothing to show

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func downloads(scheme: ColorScheme) throws {
        let rows = [
            BrowserDownloadRow(
                id: "1", name: "report.pdf", bytes: 1_200_000, total: 3_400_000, state: .inProgress),
            BrowserDownloadRow(
                id: "2",
                name: "a-very-long-name-of-a-file-that-the-page-made-up-for-the-export-2026-12-24"
                    + "-final-version.csv", bytes: 48_000, total: 48_000, state: .completed),
            BrowserDownloadRow(id: "3", name: "video.mp4", bytes: 9, total: 0, state: .canceled),
        ]
        #expect(rows.map { BrowserDownloadsList.symbol($0.state) }.count == 3)
        #expect(BrowserDownloadsList.stateText(rows[2]) == "Stopped before it was complete")
        try render(
            VStack(spacing: Tokens.Spacing.l) {
                BrowserDownloadsList(rows: rows, canMove: true, onMove: { _ in })
                BrowserDownloadsList(rows: rows, canMove: true, onMove: { _ in })
                    .environment(\.browserWords, Self.longWords)
                BrowserDownloadsList(rows: [], canMove: true, onMove: { _ in })
            }.background(Color.av.bgWindow),
            name: "t9-downloads", scheme: scheme, width: 400, height: 720)
    }

    /// No tab yet, a tab without a picture, a run that ended with tabs open, and no answer.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func nothingToShow(scheme: ColorScheme) async throws {
        func still(_ name: String, _ change: (RunBrowserModel, FakeBrowser) async -> Void)
            async throws
        {
            let client = FakeBrowser(state: Self.baseState(), jpeg: Data())
            let model = RunBrowserModel(
                client: client, runId: "r1", runActive: true, interval: 3600,
                sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
            await change(model, client)
            for height in [420.0, 240] {
                try await renderHosted(
                    RunBrowserTab(model: model, runActive: true).background(Color.av.bgWindow),
                    name: "t9-\(name)-\(Int(height))", scheme: scheme, width: 490, height: height)
            }
            model.hide()
        }
        try await still("no-tabs") { model, client in
            client.state = Self.baseState { $0.tabs = [] }
            await model.refreshState()
            #expect(model.tabs.isEmpty && model.canOpenTab)
        }
        try await still("no-picture") { model, _ in
            await model.refreshState()
            #expect(model.image == nil)
        }
        try await still("ended") { model, _ in
            await model.refreshState()
            model.setRunActive(false)
            #expect(!model.canAct)
        }
        try await still("no-answer") { model, client in
            client.fails = true
            await model.refreshState()
            #expect(model.errorText != nil && model.tabs.isEmpty)
        }
        try await still("no-answer-now") { model, client in
            await model.refreshState()
            client.fails = true
            await model.refreshState()
            #expect(model.errorText != nil && !model.tabs.isEmpty)
        }
    }

    /// The browser frame with the bird and one line, for each state with no live page.
    private func ghost(
        _ name: String, state: BrowserStateReply?, runActive: Bool, scheme: ColorScheme
    ) async throws {
        let client = FakeBrowser(
            state: state ?? BrowserStateReply(runId: "r1", supported: true), jpeg: Data())
        let model = RunBrowserModel(
            client: client, runId: "r1", runActive: runActive, interval: 3600,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        if state == nil { client.hang = true } else { await model.refreshState() }
        try await renderHosted(
            RunBrowserTab(model: model, runActive: runActive).padding(12)
                .background(Color.av.bgWindow),
            name: name, scheme: scheme, height: 420)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func ghostStates(scheme: ColorScheme) async throws {
        try await ghost("t9-ba-starting", state: nil, runActive: true, scheme: scheme)
        try await ghost(
            "t9-ba-not-running", state: BrowserStateReply(runId: "r1", supported: true),
            runActive: false, scheme: scheme)
        try await ghost(
            "t9-ba-no-browser", state: BrowserStateReply(runId: "r1", supported: false),
            runActive: true, scheme: scheme)
        try await ghost(
            "t9-ba-off", state: BrowserStateReply(runId: "r1", supported: true, off: true),
            runActive: true, scheme: scheme)
    }

    /// The agent is paused.
    @Test func paused() async throws {
        try await browser("t9-ba-paused", state: Self.baseState { $0.locked = true }) { model, _ in
            await model.takeControl()
            #expect(model.held)
        }
    }

    private func consolePage(_ model: RunBrowserModel, height: CGFloat = 460) -> some View {
        VStack(spacing: 0) {
            RunBrowserTab(model: model, runActive: true)
            RunBrowserConsoleDrawer(model: model, available: height)
        }
        .background(Color.av.bgWindow)
    }

    /// The console drawer with a log, a warning, an error and an uncaught exception.
    @Test func consoleDrawer() async throws {
        func row(_ seq: Int, _ level: String, _ text: String) -> BrowserConsoleRow {
            BrowserConsoleRow(
                seq: seq, target: "t1", level: level, text: text,
                url: "https://example.com/app.js", line: 10 + seq, ts: 0)
        }
        let state = Self.baseState {
            $0.console = [
                row(1, "log", "page loaded in 120 ms"),
                row(2, "warning", "Deprecated API used: foo()"),
                row(3, "error", "Failed to load resource: 404"),
                row(4, "error", "Uncaught TypeError: x is undefined"),
            ]
        }
        let client = FakeBrowser(state: Self.baseState(), jpeg: try Self.pageJPEG())
        let model = try await makeModel(client)
        // The daemon hands each row out once: one read takes them.
        client.state = state
        await model.refreshState()
        client.state = Self.baseState()
        model.consoleShown = true
        #expect(model.console.count == 4)
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            try await renderHosted(
                consolePage(model, height: 620),
                name: "t9-ba-console", scheme: scheme, height: 620)
            model.consoleFilter = .all
            try await renderHosted(
                consolePage(model).environment(\.browserWords, Self.longWords),
                name: "t9-ba-console-least-long", scheme: scheme,
                width: Tokens.Panel.leastTabWidth, height: 460)
            model.consoleFilter = .debug
            try await renderHosted(
                consolePage(model), name: "t9-ba-console-none", scheme: scheme, width: 490,
                height: 460)
            model.consoleFilter = .all
        }
        model.hide()
    }

    /// The tab of a run whose VM image has no browser, so the browser is off for it.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func off(scheme: ColorScheme) async throws {
        let client = FakeBrowser(
            state: BrowserStateReply(runId: "r1", supported: false), jpeg: Data())
        let model = RunBrowserModel(
            client: client, runId: "r1", runActive: true, interval: 3600,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refreshState()
        #expect(model.supported == false)
        try await renderHosted(
            RunBrowserTab(model: model, runActive: true).padding(12)
                .background(Color.av.bgWindow),
            name: "t9-browser-off", scheme: scheme, height: 200)
        model.hide()
    }

    /// The daemon turned the browser off because the sign-ins could not be set up.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func offSignIns(scheme: ColorScheme) async throws {
        let client = FakeBrowser(
            state: BrowserStateReply(runId: "r1", supported: true, off: true), jpeg: Data())
        let model = RunBrowserModel(
            client: client, runId: "r1", runActive: true, interval: 3600,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refreshState()
        #expect(model.browserOff)
        try await renderHosted(
            RunBrowserTab(model: model, runActive: true).padding(12)
                .background(Color.av.bgWindow),
            name: "t9-browser-off-signins", scheme: scheme, height: 200)
        model.hide()
    }

    // MARK: Settings and the new run sheet

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsBrowser(scheme: ColorScheme) async throws {
        let client = FakeBrowser(
            state: BrowserStateReply(runId: "r1", supported: true), jpeg: Data())
        let signIns = BrowserSignInsModel(client: client)
        await signIns.refresh()
        #expect(signIns.groups.count == 2)
        let model = try await ModelFixture.model(configFileExists: true)
        let defaults = MemoryDefaults()
        try render(
            SettingsPage(
                model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: .browser,
                browserSignIns: signIns
            ).background(Color.av.bgWindow),
            name: "t9-settings-browser", scheme: scheme, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsAbout(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(configFileExists: true)
        let defaults = MemoryDefaults()
        try render(
            SettingsPage(model: model, loginItem: FakeLoginItem(), defaults: defaults)
                .background(Color.av.bgWindow),
            name: "t9-settings-about-licence", scheme: scheme, height: 1300)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func newRunSignIns(scheme: ColorScheme) throws {
        var choice = NewRunChoice(
            folder: "/Users/preview-fixture/Sites/aviary", agentId: "claude-code")
        choice.browserScope = .all
        let sheet = NewRunSheet(
            agents: [
                NewRunAgent(
                    id: "claude-code", title: "Claude Code", models: ["opus", "sonnet"],
                    effortLevels: ["low", "medium", "high"])
            ], choice: choice, moreShown: true, onStart: { _ in }, onCancel: {})
        try render(
            sheet.background(Color.av.bgWindow).environment(\.avStaticLayout, true),
            name: "t9-newrun-sign-ins", scheme: scheme,
            width: NewRunSheet.width, height: 1100)
    }

    /// The page of a blank tab, and which addresses count as blank.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func blankTab(scheme: ColorScheme) throws {
        try render(
            BlankTabPage(onType: {}), name: "t9-browser-blank-tab", scheme: scheme, width: 600,
            height: 360)
    }

    @Test func onlyAnEmptyOrBlankAddressShowsTheBlankPage() {
        func tab(_ url: String) -> BrowserTabRow {
            BrowserTabRow(
                id: "t1", title: "", url: url, loading: false, openerId: "")
        }
        #expect(BlankTabPage.isBlank(tab("about:blank")))
        #expect(BlankTabPage.isBlank(tab("")))
        #expect(!BlankTabPage.isBlank(tab("https://example.com/")))
        #expect(!BlankTabPage.isBlank(nil))
        #expect(
            BlankTabPage.line == "Type an address, or ask the agent to open a page.")
    }
}
