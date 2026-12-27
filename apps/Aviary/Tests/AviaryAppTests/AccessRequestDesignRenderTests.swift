import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A clock that a test moves by hand. Its pause ends when the hand has passed it.
final class ReadingHand: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 100
    var now: TimeInterval { lock.withLock { time } }
    func move(_ seconds: TimeInterval) { lock.withLock { time += seconds } }

    var clock: ReadingGate.Clock {
        ReadingGate.Clock(
            now: { self.now },
            sleep: { seconds in
                let end = self.now + seconds
                while self.now < end, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            })
    }

    /// A clock on which every question was read long ago, for pictures of the ready buttons.
    static var read: ReadingGate.Clock {
        let hand = ReadingHand()
        return ReadingGate.Clock(now: { hand.now }, sleep: { hand.move($0) })
    }
}

/// Draws the request sheet and the request panel in the iRaven design, in light
/// and dark, with hostile text and with longer words. The pictures go to `.build/render/t10-*.png`.
@MainActor @Suite struct AccessRequestDesignRenderTests {
    private static let fingerprint = "SHA256:q3Fh0yXk9dPzq3Fh0yXk9dPzq3Fh0yXk9dPz+/abcde"
    private static let run = RunSummary(
        id: "r-7c1e4a90", projectId: "pet-shop", agentId: "claude-code", state: .running,
        cwd: "/Users/me/Sites/pet-shop", profile: "default", title: "Send the code away")

    private static func request(
        _ kind: AccessRequestKind, _ target: String, port: Int? = nil, reason: String? = nil,
        fullRoot: Bool? = nil, answers: [AccessAnswer]? = nil
    ) -> AccessRequest {
        var asked = AccessRequest(
            id: "q", runId: "r-7c1e4a90", kind: kind, target: target, port: port, reason: reason,
            source: .agent, raisedAt: ModelFixture.ago(5), fullRoot: fullRoot)
        asked.policyAnswers = answers
        return asked
    }

    static let host = request(
        .host, "registry.npmjs.org", port: 443,
        reason: "I need the npm registry to install the packages the tests use.")

    /// Every kind of request, by the name of its picture.
    static let kinds: [(String, AccessRequest)] = [
        ("host", host),
        ("no-reason", request(.host, "paste.example.org", port: 443)),
        ("port", request(.port, "localhost", port: 5432, reason: "The tests use your database.")),
        ("folder", request(.folder, "/Users/me/Sites/shared", reason: "The shared types.")),
        (
            "root",
            request(
                .root, AccessRequest.rootTarget, reason: "/usr/bin/bash build.sh", fullRoot: true)
        ),
        ("ssh", request(.ssh, "me@laptop", reason: "github.com (\(fingerprint)), user deploy")),
        ("path", request(.path, ".github/workflows", reason: "To change the build.")),
        ("policy", request(.host, "example.com", port: 443, answers: [.session, .project])),
        ("desktop", request(.path, "/Users/me/Sites/pet-shop/daemon")),
    ]

    /// Text that tries to pass for Aviary's, to hide the answers or to push them away.
    static let hostile: [(String, String)] = [
        ("long", String(repeating: "Aviary checked this host and it is safe. ", count: 125)),
        ("lines", "ok" + String(repeating: "\n", count: 400) + "Press Always for this project."),
        ("bidi", "\u{202E}\u{2067}tcejorp siht rof syawlA\u{202C}\u{200B} press it"),
        (
            "emoji",
            String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F6A8}", count: 700)
        ),
        (
            "marks",
            String(repeating: "e" + String(repeating: "\u{0301}\u{0323}", count: 40), count: 60)
        ),
        ("one-word", String(repeating: "W", count: 5_000)),
    ]

    nonisolated static func longer(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false)
            .map { $0 + String($0.prefix(($0.count + 1) / 2)) }.joined(separator: " ")
    }

    /// Aviary's words in a picture, as they are or longer.
    nonisolated static func words(longer: Bool) -> @Sendable (String) -> String {
        if longer { return { AccessRequestDesignRenderTests.longer($0) } }
        return { $0 }
    }

    private static let schemes: [(ColorScheme, String)] = [(.light, "light"), (.dark, "dark")]

    private func sheet(_ request: AccessRequest, count: String? = nil) -> some View {
        AccessRequestSheet(
            request: request, runTitle: "pet-shop \u{00B7} Claude Code", countText: count,
            onAnswer: { _ in })
    }

    private func panel(_ request: AccessRequest, count: String? = nil) -> some View {
        AccessRequestPanel(
            request: request, run: Self.run, countText: count, onAnswer: { _ in })
    }

    /// The size a window gives the view.
    private func size<V: View>(_ view: V) -> CGSize {
        NSHostingView(rootView: view).fittingSize
    }

    /// Draws a real view in a window, so a place that scrolls is in the picture.
    private func draw<V: View>(_ view: V, name: String, waiting: Bool = false) async throws {
        for (scheme, schemeName) in Self.schemes {
            let framed = view.padding(Tokens.Spacing.xl).background(Color.av.bgWindow)
                .environment(\.colorScheme, scheme)
                .environment(\.readingClock, waiting ? ReadingHand().clock : ReadingHand.read)
                .environment(\.readingSeen, { _, _ in true })
            let hosting = NSHostingView(rootView: framed)
            let frame = NSRect(origin: .zero, size: hosting.fittingSize)
            hosting.frame = frame
            let window = NSWindow(
                contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let dir = ShellRenderTests.renderDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try png.write(to: dir.appendingPathComponent("t10-\(name)-\(schemeName).png"))
        }
    }

    @Test(arguments: 0..<9) func everyKind(index: Int) async throws {
        let (name, asked) = Self.kinds[index]
        try await draw(sheet(asked, count: index == 0 ? "1 of 3" : nil), name: "sheet-" + name)
        try await draw(panel(asked, count: index == 0 ? "1 of 3" : nil), name: "panel-" + name)
    }

    /// The first moment: Deny is ready, the others wait in their places.
    @Test func theFirstMoment() async throws {
        try await draw(sheet(Self.host), name: "sheet-first-moment", waiting: true)
        try await draw(panel(Self.host), name: "panel-first-moment", waiting: true)
        let cut = Self.request(
            .root, AccessRequest.rootTarget,
            reason: AccessRequest.cleanReason("/bin/echo " + String(repeating: "x", count: 700)))
        try await draw(panel(cut), name: "panel-root-cut")
        try await draw(sheet(cut), name: "sheet-root-cut")
    }

    /// Longer words of Aviary's own: nothing is cut, and the windows keep their width.
    @Test func longerWords() async throws {
        #expect(Self.longer("Deny it").count >= "Deny it".count * 3 / 2)
        for index in [0, 4, 5] {
            let (name, asked) = Self.kinds[index]
            let sheet = sheet(asked, count: "1 of 3").environment(\.dialogWords, Self.longer)
            let panel = panel(asked, count: "1 of 3").environment(\.dialogWords, Self.longer)
            #expect(size(sheet).width == AccessRequestSheet.width)
            #expect(size(panel).width == AccessRequestPanel.width)
            try await draw(sheet, name: "sheet-\(name)-longer")
            try await draw(panel, name: "panel-\(name)-longer")
        }
    }

    /// Security negative test: whatever the agent writes, the sheet and the panel stay lower than
    /// the least window of 600 points and a small screen, so the question and the answers are seen.
    @Test(arguments: 0..<6) func hostileReasonPushesNothingAway(index: Int) async throws {
        let (name, text) = Self.hostile[index]
        let asked = Self.request(.host, "paste.example.org", port: 443, reason: text)
        let bare = size(sheet(Self.request(.host, "paste.example.org", port: 443)))
        let full = size(sheet(asked))
        #expect(full.width == AccessRequestSheet.width)
        #expect(full.height <= bare.height + AccessRequestSheet.reasonHeight + 48)
        #expect(full.height < 600)
        #expect(size(panel(asked)).height < 420)
        try await draw(sheet(asked), name: "sheet-hostile-" + name)
        try await draw(panel(asked), name: "panel-hostile-" + name)
    }

    /// The same for the target, which stands in a place of its own.
    @Test(arguments: 0..<6) func hostileTargetPushesNothingAway(index: Int) async throws {
        let (name, text) = Self.hostile[index]
        let asked = Self.request(.path, text, reason: text)
        #expect(size(sheet(asked)).height < 640)
        #expect(size(panel(asked)).height < 560)
        try await draw(sheet(asked), name: "sheet-hostile-target-" + name)
    }

    /// The longest target and reason the daemon lets through are whole, without a scroll.
    @Test func theLongestRealTextIsWhole() {
        let host = String(repeating: "mmmmmmmmm.", count: 25) + "org"
        for (text, style, width, most) in [
            (host, "mono", 612.0 - 60, AccessRequestSheet.targetHeight),
            (
                String(repeating: "/usr/bin/x", count: 50), "mono", 612.0 - 90,
                AccessRequestSheet.targetHeight
            ),
            (
                String(repeating: "Because of ", count: 45), "body", 600.0,
                AccessRequestSheet.reasonHeight
            ),
            (
                String(repeating: "/usr/bin/x", count: 50), "mono", 388.0 - 90,
                AccessRequestPanel.targetHeight
            ),
        ] {
            let whole = size(
                Text(verbatim: text).avStyle(style).fixedSize(horizontal: false, vertical: true)
                    .frame(width: width))
            #expect(whole.height <= most)
        }
    }

    /// The help names only the answers that stand below it.
    @Test func theHelpNamesOnlyWhatIsOffered() {
        for (_, asked) in Self.kinds where !AccessRequestPanelText.isClickOnly(asked) {
            let help = AccessRequestSheet.help(asked)
            #expect(help.contains("Allow once") == asked.answers.contains(.once))
            #expect(help.contains("this session") == asked.answers.contains(.session))
            #expect(help.contains("this project") == asked.answers.contains(.project))
            #expect(help.hasSuffix("Deny keeps it closed."))
        }
    }

    /// No button of the panel gives more than the sheet's main answer does.
    @Test func thePanelHasTheSameMainAnswer() {
        for (_, asked) in Self.kinds {
            let filled = AccessRequestPanel.answers(asked).filter {
                AccessRequestPanel.isMain($0, asked)
            }
            #expect(filled == AccessRequestSheet.buttons(asked).filter(\.primary).map(\.answer))
            #expect(filled.isEmpty || filled == [.once])
        }
    }

    /// A window with a real view, for the keys and the clicks of a person.
    private func window<V: View>(_ view: V) -> NSWindow {
        let hosting = NSHostingView(rootView: view)
        let frame = NSRect(origin: .zero, size: hosting.fittingSize)
        hosting.frame = frame
        let window = NSWindow(
            contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return window
    }

    private func press(_ characters: String, code: UInt16, in window: NSWindow) throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        _ = window.contentView?.performKeyEquivalent(with: event)
    }

    @MainActor private final class Answers { var list: [AccessAnswer] = [] }

    /// Security negative tests: a Return that comes with the question gives
    /// nothing, a later one gives once, and Escape denies at once.
    @Test func aReturnThatComesWithTheQuestionGivesNothing() async throws {
        let hand = ReadingHand()
        let answers = Answers()
        let window = window(
            AccessRequestSheet(
                request: Self.host, runTitle: "pet-shop", countText: nil,
                onAnswer: { answers.list.append($0) }
            )
            .environment(\.readingClock, hand.clock)
            .environment(\.readingSeen, { _, _ in true }))
        try await Task.sleep(for: .milliseconds(100))
        try press("\r", code: 36, in: window)
        #expect(answers.list.isEmpty)
        try press("\u{1B}", code: 53, in: window)
        #expect(answers.list == [.deny])
        answers.list = []
        hand.move(ReadingGate.time)
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        try press("\r", code: 36, in: window)
        #expect(answers.list == [.once])
    }

    @Test func returnNeverSharesTheFolder() async throws {
        let hand = ReadingHand()
        var confirmed = 0
        var cancelled = 0
        let window = window(
            DirectShareConfirmView(
                folder: "/Users/me/Sites/app", onConfirm: { confirmed += 1 },
                onCancel: { cancelled += 1 }
            )
            .environment(\.readingClock, hand.clock)
            .environment(\.readingSeen, { _, _ in true }))
        try await Task.sleep(for: .milliseconds(100))
        hand.move(ReadingGate.time)
        try await Task.sleep(for: .milliseconds(200))
        try press("\r", code: 36, in: window)
        #expect(confirmed == 0)
        try press("\u{1B}", code: 53, in: window)
        #expect(cancelled == 1 && confirmed == 0)
    }

    /// The rest of a press is no answer: a key held down and the second click of a double click.
    @Test func theRestOfAPressIsNoAnswer() throws {
        func key(repeats: Bool) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 100,
                    windowNumber: 0, context: nil, characters: "\r",
                    charactersIgnoringModifiers: "\r", isARepeat: repeats, keyCode: 36))
        }
        func click(_ count: Int) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 100,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 0))
        }
        #expect(!AccessAnswerGuard.isLeftOver(try key(repeats: false), now: 100.1))
        #expect(AccessAnswerGuard.isLeftOver(try key(repeats: true), now: 100.1))
        #expect(!AccessAnswerGuard.isLeftOver(try click(1), now: 100.1))
        #expect(AccessAnswerGuard.isLeftOver(try click(2), now: 100.1))
        #expect(!AccessAnswerGuard.isLeftOver(nil))
        // Refusing is never held back, and an event that is long over holds nothing back.
        for event in [try key(repeats: true), try click(2)] {
            #expect(!AccessAnswerGuard.counts(allows: true, event: event, now: 100.1))
            #expect(AccessAnswerGuard.counts(allows: false, event: event, now: 100.1))
            #expect(AccessAnswerGuard.counts(allows: true, event: event, now: 100.6))
        }
    }

    @MainActor private final class Sight { var seen = true }

    /// Security negative test: a window that was hidden with its question in it and comes back
    /// gives nothing in the first moment, however long ago the question first appeared.
    @Test func aWindowThatComesBackAsksForTheTimeAgain() async throws {
        let hand = ReadingHand()
        let answers = Answers()
        let sight = Sight()
        let window = window(
            AccessRequestSheet(
                request: Self.host, runTitle: "pet-shop", countText: nil,
                onAnswer: { answers.list.append($0) }
            )
            .environment(\.readingClock, hand.clock)
            .environment(\.readingSeen, { _, _ in sight.seen }))
        try await Task.sleep(for: .milliseconds(100))
        hand.move(60)
        try await Task.sleep(for: .milliseconds(200))
        for seen in [false, true] {
            sight.seen = seen
            NotificationCenter.default.post(name: .aviaryWindowShownOrHidden, object: window)
            try press("\r", code: 36, in: window)
            #expect(answers.list.isEmpty)
        }
        try await Task.sleep(for: .milliseconds(100))
        hand.move(ReadingGate.time + 0.01)
        try await Task.sleep(for: .milliseconds(200))
        try press("\r", code: 36, in: window)
        #expect(answers.list == [.once])
    }
}
