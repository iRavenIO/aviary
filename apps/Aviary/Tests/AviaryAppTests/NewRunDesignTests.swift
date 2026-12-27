import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// New Run and the question about the real folder in the iRaven design: what
/// starts is what started before, what makes a run less safe stays in sight, and the pictures
/// `.build/render/t11-*.png` in light and dark.
@MainActor @Suite struct NewRunDesignTests {
    private static let folder = "/Users/preview-fixture/Sites/pet-shop"
    private static let agents = [
        NewRunAgent(
            id: "claude-code", title: "Claude Code",
            models: ["claude-opus-5-6", "claude-sonnet-5"],
            effortLevels: ["low", "medium", "high"]),
        NewRunAgent(id: "codex", title: "Codex", effortLevels: ["low", "high"]),
    ]

    // MARK: What starts

    /// The request as the sheet made it before the task came first, written out by hand.
    private func requestBefore(_ choice: NewRunChoice) throws -> StartRunRequest {
        let folder = try #require(choice.folder)
        var request = StartRunRequest(
            agentId: try #require(choice.agentId), projectRoot: folder, workingFolder: folder,
            detached: true)
        request.profile = choice.profile
        request.filesystemMode = choice.filesystemMode
        request.guestUser = choice.guestUser.map { GuestUser($0) }
        request.networkMode = choice.networkMode
        request.allow = choice.allowHosts
        request.changeApply = choice.changeApply
        request.cpus = choice.cpus
        request.memory = choice.memory
        request.model = choice.model
        request.effort = choice.effort
        request.browserScope = choice.browserScope.rawValue
        request.keepRunning = choice.keepRunning
        if choice.keepRunning == true { request.restart = choice.restart?.rawValue }
        return request
    }

    private func fields(_ request: StartRunRequest) throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
        return try #require(object as? [String: Any]).mapValues { String(describing: $0) }
    }

    private static func choices() -> [NewRunChoice] {
        let plain = NewRunChoice(folder: folder, agentId: "claude-code")
        let changes: [(inout NewRunChoice) -> Void] = [
            { _ in }, { $0.agentId = "codex" }, { $0.model = "claude-opus-5-6" },
            { $0.effort = "high" }, { $0.networkMode = .open }, { $0.networkMode = .blocked },
            {
                $0.networkMode = .allowlist
                $0.allowText = "example.com\npypi.org:443"
            },
            { $0.allowText = "example.com" }, { $0.filesystemMode = .direct },
            { $0.filesystemMode = .isolated }, { $0.guestUser = "root" },
            { $0.changeApply = .automatic }, { $0.cpus = 4 }, { $0.memory = "8GB" },
            { $0.profile = "full-access" }, { $0.browserScope = .all },
            {
                $0.keepRunning = true
                $0.restart = .never
            },
            { $0.keepRunning = false },
        ]
        var all = plain
        return changes.map { change in
            var one = plain
            change(&one)
            change(&all)
            return one
        } + [all]
    }

    /// The same choices start the same run, field by field.
    @Test func theSameChoicesStartTheSameRun() throws {
        for choice in Self.choices() {
            let now = try fields(try #require(choice.request()))
            let before = try fields(try requestBefore(choice))
            for key in Set(now.keys).union(before.keys).sorted() {
                #expect(now[key] == before[key], "\(key)")
            }
            #expect(now["prompt"] == nil)
        }
    }

    /// The task is the one new field. It is sent as the prompt and changes no other field.
    @Test func theTaskIsSentAsThePromptAndNothingElseChanges() throws {
        for choice in Self.choices() {
            var asked = choice
            asked.task = "  Fix the rounding error\nin the checkout total \n"
            var now = try fields(try #require(asked.request()))
            let sent = now.removeValue(forKey: "prompt")
            #expect(sent == "Fix the rounding error\nin the checkout total")
            #expect(now == (try fields(try requestBefore(choice))))
        }
        var empty = NewRunChoice(folder: Self.folder, agentId: "codex")
        empty.task = " \n "
        #expect(try #require(empty.request()).prompt == nil)
        // A text the request cannot carry is refused, never cut or dropped.
        empty.task = String(repeating: "x", count: RunPrompt.maxBytes + 1)
        #expect(empty.startBlocker?.hasPrefix("The task is too long.") == true)
        #expect(empty.request() == nil)
    }

    /// The files choice does not promise a review.
    @Test func bothKindsOfFilesNameTheFolder() {
        #expect(RunSettingsText.filesTitle(.isolated) == "A copy of your folder")
        #expect(RunSettingsText.filesTitle(.direct) == "Your folder itself")
    }

    /// The task is of one run: it is not kept for the folder.
    @Test func theTaskIsNotKept() throws {
        let defaults = MemoryDefaults()
        for var choice in Self.choices() {
            let plain = choice
            choice.task = "a private word"
            choice.remember(in: defaults)
            let kept = try #require(NewRunChoice.remembered(folder: Self.folder, in: defaults))
            #expect(kept == plain)
            let data = try #require(defaults.data(forKey: "newRun.lastChoice." + Self.folder))
            #expect(!String(decoding: data, as: UTF8.self).contains("private"))
        }
    }

    // MARK: What is less safe

    /// Every profile that opens the network or gives root says so, not only the modes.
    @Test func aProfileSaysWhatItOpens() {
        let open = NewRunChoice.openNetworkWarning
        let root = NewRunChoice.rootWarning
        let expected: [String: [String]] = [
            "strict": [], "open-network": [open], "direct": [open], "full-access": [open, root],
        ]
        for profile in NewRunChoice.profiles {
            var choice = NewRunChoice(folder: Self.folder, agentId: "codex")
            choice.profile = profile
            #expect(choice.warnings == expected[profile])
            #expect(
                DirectShareConfirmation.impliesDirect(choice)
                    == ["direct", "full-access"].contains(profile))
        }
    }

    /// "More" opens for a kept choice that stands inside it, and not for the network and the files,
    /// which always stand outside.
    @Test func moreOpensOnlyForWhatStandsInIt() {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        choice.networkMode = .open
        choice.filesystemMode = .direct
        choice.task = "Do it"
        #expect(!choice.hasMoreChoices)
        choice.allowText = "example.com"
        #expect(choice.hasMoreChoices)
        choice.networkMode = .allowlist
        #expect(!choice.hasMoreChoices)
        choice.effort = "low"
        #expect(choice.hasMoreChoices)
    }

    /// Every warning stands above the buttons, where nothing scrolls it away.
    @Test func everyWarningStandsAboveTheButtons() {
        var choice = NewRunChoice(folder: Self.folder, agentId: "codex")
        #expect(NewRunSheet.warnings(choice).isEmpty)
        choice.networkMode = .open
        #expect(NewRunSheet.warnings(choice) == [NewRunChoice.openNetworkWarning])
        choice.filesystemMode = .direct
        choice.guestUser = "root"
        #expect(
            NewRunSheet.warnings(choice) == [
                NewRunChoice.openNetworkWarning, DirectShareConfirmation.caption,
                NewRunChoice.rootWarning,
            ])
    }

    /// Return alone does not start the run; Command-Return does.
    @Test func onlyCommandReturnStarts() async throws {
        let defaults = MemoryDefaults()
        var started = 0
        let hosting = NSHostingView(
            rootView: NewRunSheet(
                agents: Self.agents, choice: NewRunChoice(folder: Self.folder, agentId: "codex"),
                defaults: defaults, onStart: { _ in started += 1 }, onCancel: {}))
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        for (flags, count) in [(NSEvent.ModifierFlags(), 0), (.command, 1)] {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\r",
                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = hosting.performKeyEquivalent(with: event)
            #expect(started == count)
        }
    }

    // MARK: Pictures

    private func sheet(
        _ change: (inout NewRunChoice) -> Void = { _ in }, error: String? = nil, busy: Bool = false,
        more: Bool = false, longer: Bool = false
    ) -> some View {
        var choice = NewRunChoice(folder: Self.folder, agentId: "claude-code")
        change(&choice)
        let words = AccessRequestDesignRenderTests.words(longer: longer)
        return NewRunSheet(
            agents: Self.agents, choice: choice, errorText: error, busy: busy, moreShown: more,
            onStart: { _ in }, onCancel: {}
        ).environment(\.dialogWords, words)
    }

    /// Over the page it stands on, in a window of `window`.
    private func draw<V: View>(
        _ view: V, name: String, window size: CGSize = CGSize(width: 900, height: 600)
    ) async throws {
        for (scheme, schemeName) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let framed = view.clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.dialog))
                .frame(width: size.width, height: size.height)
                .background(Color.av.bgWindow)
                .environment(\.colorScheme, scheme)
                .environment(\.readingClock, ReadingHand.read)
                .environment(\.readingSeen, { _, _ in true })
            let hosting = NSHostingView(rootView: framed)
            let frame = NSRect(origin: .zero, size: size)
            hosting.frame = frame
            let window = NSWindow(
                contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(150))
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let dir = ShellRenderTests.renderDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try png.write(to: dir.appendingPathComponent("t11-\(name)-\(schemeName).png"))
        }
    }

    private func size<V: View>(_ view: V) -> CGSize {
        NSHostingView(rootView: view).fittingSize
    }

    @Test func pictures() async throws {
        try await draw(sheet({ $0.folder = nil }), name: "new-run-empty")
        try await draw(
            sheet { $0.task = "Fix the rounding error in the checkout total" }, name: "new-run")
        try await draw(
            sheet {
                $0.networkMode = .open
                $0.filesystemMode = .direct
                $0.guestUser = "root"
            }, name: "new-run-less-safe")
        try await draw(
            sheet {
                $0.networkMode = .allowlist
                $0.allowText = "github.com\nregistry.npmjs.org"
            }, name: "new-run-allow-list")
        try await draw(
            sheet(
                error: "The run could not start: the background service does not answer.",
                busy: true), name: "new-run-error")
        try await draw(sheet({ $0.cpus = 0 }, more: true), name: "new-run-more")
        try await draw(
            sheet({ $0.keepRunning = true }, more: true).environment(\.avStaticLayout, true)
                .fixedSize(horizontal: false, vertical: true),
            name: "new-run-more-whole", window: CGSize(width: 900, height: 600))
        for longer in [false, true] {
            let ask = DirectShareConfirmView(folder: Self.folder, onConfirm: {}, onCancel: {})
                .environment(
                    \.dialogWords, AccessRequestDesignRenderTests.words(longer: longer))
            #expect(size(ask).width == DirectShareConfirmView.width)
            #expect(size(ask).height < 600)
            try await draw(ask, name: longer ? "direct-longer" : "direct")
        }
        try await draw(sheet(longer: true), name: "new-run-longer")
        try await draw(sheet(more: true, longer: true), name: "new-run-more-longer")
    }

    /// The sheet keeps its width and stays lower than the least window, whatever stands in it, so
    /// Start and Cancel are always seen.
    @Test func theSheetFitsTheLeastWindow() {
        let everything: (inout NewRunChoice) -> Void = {
            $0.task = String(repeating: "A long task. ", count: 200)
            $0.networkMode = .open
            $0.filesystemMode = .direct
            $0.keepRunning = true
            $0.folder =
                "/Users/preview-fixture/" + String(repeating: "very-long-folder/", count: 20)
        }
        for longer in [false, true] {
            for more in [false, true] {
                let size = size(sheet(everything, more: more, longer: longer))
                #expect(size.width == NewRunSheet.width)
                #expect(size.height <= 600)
            }
        }
    }
}
