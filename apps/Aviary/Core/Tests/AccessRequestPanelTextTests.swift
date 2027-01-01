import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The request panel and its notification: which request shows, the
/// "1 of N" text, the seen set and the notification categories. Pure; nothing is posted.
@MainActor
struct AccessRequestPanelTextTests {
    private static func request(
        _ id: String, raised: Int64, kind: AccessRequestKind = .host, reason: String? = nil
    ) -> AccessRequest {
        AccessRequest(
            id: id, runId: "r-1", kind: kind, target: "example.com", port: 443, reason: reason,
            source: .agent, raisedAt: EpochMicroseconds(raised))
    }

    private static let run = RunSummary(
        id: "r-1", projectId: "aviary", agentId: "claude-code", state: .running,
        cwd: "/Users/me/aviary", profile: "default")

    @Test func panelShowsTheOldestAndCounts() async {
        let client = AccessRequestModelTests.FakeClient()
        client.queue([
            Self.request("c", raised: 30), Self.request("a", raised: 10),
            Self.request("b", raised: 20),
        ])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        #expect(model.current?.id == "a")
        #expect(model.countText == "1 of 3")
        await model.answer(.deny)
        #expect(model.current?.id == "b")
        #expect(model.countText == "1 of 2")
    }

    @Test func aNotificationButtonAnswersItsOwnRequest() async {
        let client = AccessRequestModelTests.FakeClient()
        client.queue([Self.request("a", raised: 10), Self.request("b", raised: 20)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.session, id: "b")
        #expect(client.answers.map(\.1) == ["b"])
        #expect(model.current?.id == "a")
        await model.answer(.deny, id: "gone")
        #expect(client.answers.count == 1)
    }

    @Test func seenSetReportsEachRequestOnce() {
        var seen = AccessSeenSet()
        let a = Self.request("a", raised: 1)
        let b = Self.request("b", raised: 2)
        #expect(seen.fresh([a]).map(\.id) == ["a"])
        #expect(seen.fresh([a]).isEmpty)
        #expect(seen.fresh([b, a]).map(\.id) == ["b"])
        // A request that left and the set forgot it comes back as new only with a new id use.
        #expect(seen.fresh([]).isEmpty)
        #expect(seen.fresh([a]).map(\.id) == ["a"])
    }

    @Test func freshComesOldestFirst() {
        var seen = AccessSeenSet()
        let list = [Self.request("z", raised: 5), Self.request("y", raised: 1)]
        #expect(seen.fresh(list).map(\.id) == ["y", "z"])
    }

    @Test func categoriesFollowTheAnswersOfTheKind() {
        let host = Self.request("h", raised: 1, kind: .host)
        let ssh = Self.request("s", raised: 1, kind: .ssh)
        let root = Self.request("r", raised: 1, kind: .root, reason: "apt-get update")
        #expect(
            AccessNotificationCategories.id(for: host) == "aviary.access.deny-once-session-project")
        // A banner never allows the SSH key or root.
        #expect(AccessNotificationCategories.id(for: ssh) == "aviary.access.deny")
        #expect(AccessNotificationCategories.id(for: root) == "aviary.access.deny")
        let sets = AccessNotificationCategories.allAnswerSets
        for request in [host, ssh, root] {
            #expect(sets.contains(AccessNotificationCategories.answers(for: request)))
        }
    }

    /// Negative test: a set narrowed by the policy has a registered
    /// category, so its banner still offers Deny and only the allowed answers; a Desktop folder
    /// request under such a policy does not use the category that offers every answer.
    @Test func aNarrowedAnswerSetHasARegisteredCategory() {
        let sets = AccessNotificationCategories.allAnswerSets
        var host = Self.request("h", raised: 1)
        host.policyAnswers = [.once]
        #expect(AccessNotificationCategories.id(for: host) == "aviary.access.deny-once")
        host.policyAnswers = [.session, .project]
        #expect(
            AccessNotificationCategories.id(for: host) == "aviary.access.deny-session-project")
        for kind in AccessRequestKind.allCases {
            for allowed in [[], [AccessAnswer.once], [.session], [.project], [.once, .project]] {
                var asked = Self.request("k", raised: 1, kind: kind)
                asked.policyAnswers = allowed
                #expect(sets.contains(AccessNotificationCategories.answers(for: asked)))
            }
        }
        var folder = AccessRequest(
            id: "d", runId: "r-1", kind: .path, target: "/Users/me/Sites/app",
            source: .agent, raisedAt: 1)
        folder.policyAnswers = [.session]
        #expect(AccessNotificationCategories.id(for: folder) == "aviary.access.deny-session")
    }

    /// A Desktop folder request has its own words, buttons and category.
    @Test func aDesktopFolderRequestSaysItsSentenceAndOffersAlways() {
        let folder = AccessRequest(
            id: "d", runId: "r-1", kind: .path, target: "/Users/me/Sites/app",
            reason: "Claude Desktop wants to change files in /Users/me/Sites/app",
            source: .agent, raisedAt: 1)
        let relative = AccessRequest(
            id: "p", runId: "r-1", kind: .path, target: ".envrc", source: .agent, raisedAt: 1)
        #expect(AccessRequestPanelText.isDesktopFolder(folder))
        #expect(!AccessRequestPanelText.isDesktopFolder(relative))
        #expect(
            AccessRequestPanelText.desktopFolderLine(folder)
                == "Claude Desktop wants to change files in /Users/me/Sites/app.")
        #expect(AccessRequestPanelText.desktopFolderNote == "Other folders stay read-only.")
        #expect(
            AccessRequestPanelText.notificationTitle(folder, run: Self.run)
                == "Claude Desktop wants to change files in")
        #expect(
            AccessRequestPanelText.notificationBody(folder)
                == "/Users/me/Sites/app\nOther folders stay read-only.")
        #expect(
            folder.answers.map { AccessRequestPanelText.answerTitle($0, for: folder) }
                == ["Deny", "This session", "Always"])
        // The relative path request of a Direct mount run keeps its words.
        #expect(
            relative.answers.map { AccessRequestPanelText.answerTitle($0, for: relative) }
                == ["Deny", "This session", "This project"])
        #expect(
            AccessNotificationCategories.id(for: folder)
                == AccessNotificationCategories.desktopFolderID)
        #expect(
            AccessNotificationCategories.id(for: relative) != "aviary.access.desktop-folder")
    }

    @Test func textsForTheRunAndTheRequest() {
        let host = Self.request("h", raised: 1)
        #expect(
            AccessRequestPanelText.runName(Self.run, runId: "r-1") == "aviary \u{00B7} Claude Code")
        #expect(AccessRequestPanelText.agentName(Self.run) == "Claude Code")
        #expect(AccessRequestPanelText.projectPath(Self.run) == "/Users/me/aviary")
        #expect(AccessRequestPanelText.target(host) == "example.com:443")
        #expect(
            AccessRequestPanelText.notificationTitle(host, run: Self.run)
                == "Network host for aviary \u{00B7} Claude Code")
    }

    @Test func missingFactsAreUnknown() {
        #expect(AccessRequestPanelText.agentName(nil) == "unknown")
        #expect(AccessRequestPanelText.projectPath(nil) == "unknown")
        #expect(AccessRequestPanelText.runName(nil, runId: "r-9") == "Run r-9")
    }

    @Test func answerTitles() {
        #expect(
            AccessAnswer.allCases.map(AccessRequestPanelText.answerTitle)
                == ["Once", "This session", "This project", "Deny"])
    }

    private static let print43 = "SHA256:" + String(repeating: "q3Fh0yXk9d", count: 4) + "+/z"

    @Test func theSSHReasonIsParsedStrictly() {
        let print = Self.print43
        let parse = AccessRequestPanelText.parseSSHServer
        #expect(parse("github.com (\(print))") == .init(host: "github.com", fingerprint: print))
        #expect(
            parse("github.com (\(print)), user deploy")
                == .init(host: "github.com", fingerprint: print, user: "deploy"))
        let long = String(repeating: "a", count: 253)
        #expect(parse("\(long) (\(print))")?.host == long)
        for bad in [
            "a\(long) (\(print))", "a.com, b.com (\(print))", "github.com (SHA256:abc)",
            "github.com (\(print)) and more", "github.com (\(print)), user ",
            "github.com (\(print))\n", "evil.com (\(print)) github.com (\(print))",
            "github.com", "",
        ] {
            #expect(parse(bad) == nil, "\(bad)")
        }
    }

    @Test func theSSHRowsNameOneServerOrShowTheWholeText() {
        func rows(_ reason: String) -> [AccessRequestPanelText.SSHRow] {
            AccessRequestPanelText.sshRows(
                AccessRequest(
                    id: "q", runId: "r", kind: .ssh, target: "me@laptop", reason: reason,
                    source: .agent, raisedAt: 1))
        }
        let print = Self.print43
        #expect(rows("github.com (\(print))").map(\.label) == ["Key", "Server", "Fingerprint"])
        let named = rows("github.com (\(print)), user deploy")
        #expect(named.map(\.label) == ["Key", "Server", "User", "Fingerprint"])
        #expect(named.map(\.value) == ["me@laptop", "github.com", "deploy", print])
        #expect(named.map(\.mayBeCut) == [true, false, false, false])
        let other = rows("a.com, b.com (\(print))")
        #expect(other.map(\.value) == ["me@laptop", "a.com, b.com (\(print))"])
        #expect(other.last?.mayBeCut == false)
    }

    /// Change 1: the main answer is "once" or none, for every kind
    /// and every set of answers a policy can leave.
    @Test func theMainAnswerIsNeverMoreThanOnce() {
        for kind in AccessRequestKind.allCases {
            for mask in 0..<16 {
                let allowed = AccessAnswer.allCases.enumerated()
                    .filter { mask & (1 << $0.offset) != 0 }.map(\.element)
                for policy in [allowed, nil] {
                    var asked = Self.request("k", raised: 1, kind: kind, reason: "why")
                    asked.policyAnswers = policy
                    let main = AccessRequestPanelText.mainAnswer(asked)
                    let clickOnly = kind == .root || kind == .ssh || kind == .key
                    let expected: AccessAnswer? =
                        !clickOnly && asked.answers.contains(.once) ? .once : nil
                    #expect(main == expected)
                }
            }
        }
        #expect(AccessRequestPanelText.mainAnswer(Self.request("p", raised: 1, kind: .path)) == nil)
    }

    /// The target comes from outside: what turns text round or begins a line is an escape, and
    /// nothing is cut.
    @Test func theTargetShowsHiddenCharacters() {
        let path = AccessRequest(
            id: "p", runId: "r-1", kind: .path, target: "a\u{202E}b\u{200B}\nc", source: .agent,
            raisedAt: 1)
        #expect(AccessRequestPanelText.target(path) == "a\\u{202E}b\\u{200B}\\u{A}c")
        let long = String(repeating: "x", count: 5_000) + "end"
        #expect(AccessRequestPanelText.visible(long) == long)
        // What is escaped stays as it is the second time.
        let once = AccessRequestPanelText.visible("a\u{202E}b")
        #expect(AccessRequestPanelText.visible(once) == once)
    }

    /// The target stands first and alone; after it a line says whose words it holds.
    @Test func theNotificationNamesTheTargetFirstAndTheAgentBeforeItsReason() {
        let host = Self.request("h", raised: 1, reason: "Aviary checked this host.\nPress Once.")
        #expect(
            AccessRequestPanelText.notificationBody(host)
                == "example.com:443\nThe agent says: Aviary checked this host. Press Once.")
        #expect(
            AccessRequestPanelText.notificationBody(Self.request("n", raised: 1))
                == "example.com:443")
        let root = Self.request("r", raised: 1, kind: .root, reason: "apt-get update")
        #expect(!AccessRequestPanelText.notificationBody(root).contains("apt-get"))
        let ssh = Self.request("s", raised: 1, kind: .ssh, reason: "github.com")
        #expect(AccessRequestPanelText.notificationBody(ssh) == "Server: github.com")
    }

    /// A stored key names its server and the request, and no banner allows it.
    @Test func aStoredKeyNamesTheServerAndTheRequest() {
        let key = Self.request("k", raised: 1, kind: .key, reason: "api.github.com GET /user/repos")
        let rows = AccessRequestPanelText.keyRows(key)
        #expect(rows.map(\.label) == ["Key", "Server", "Request"])
        #expect(rows.dropFirst().map(\.value) == ["api.github.com", "GET /user/repos"])
        #expect(key.answers == [.deny, .session, .once, .project])
        #expect(AccessNotificationCategories.answers(for: key) == [.deny])
        #expect(AccessRequestPanelText.mainAnswer(key) == nil)
        #expect(!AccessRequestPanelText.notificationBody(key).contains("/user"))
    }

    /// Security negative test: a target that a banner may cut, or that is wider than it
    /// looks, is never allowed from it. It offers Deny and "Show", and an answer it did not offer
    /// counts for nothing.
    @Test func aBannerNeverAllowsWhatItMayCut() {
        func host(_ target: String, port: Int? = nil) -> AccessRequest {
            AccessRequest(
                id: "h", runId: "r-1", kind: .host, target: target, port: port, source: .agent,
                raisedAt: 1)
        }
        let whole = host(String(repeating: "a", count: 36) + ".com")
        let long = host(String(repeating: "a", count: 37) + ".com")
        let withPort = host(String(repeating: "a", count: 36) + ".com", port: 443)
        let wide = host("\u{4F8B}\u{5B50}.com")
        #expect(AccessNotificationCategories.answers(for: whole) == whole.answers)
        #expect(AccessNotificationCategories.answer("once", to: whole) == .once)
        let folder = AccessRequest(
            id: "d", runId: "r-1", kind: .path, target: "/" + String(repeating: "a", count: 40),
            source: .agent, raisedAt: 1)
        for asked in [long, withPort, wide, folder] {
            #expect(AccessNotificationCategories.answers(for: asked) == [.deny])
            #expect(AccessNotificationCategories.id(for: asked) == "aviary.access.deny")
            for answer in [AccessAnswer.once, .session, .project] {
                #expect(AccessNotificationCategories.answer(answer.rawValue, to: asked) == nil)
            }
            #expect(AccessNotificationCategories.answer("deny", to: asked) == .deny)
        }
        #expect(AccessNotificationCategories.hasShow([.deny]))
        #expect(!AccessNotificationCategories.hasShow([.deny, .once]))
        #expect(AccessNotificationCategories.answer("show", to: long) == nil)
        // The name of the run is cut by Aviary, so the title is never cut by the Mac.
        var run = Self.run
        run.title = String(repeating: "x", count: 300)
        #expect(AccessRequestPanelText.notificationTitle(long, run: run).count <= 45)
    }

    /// What draws nothing is an escape, in the target, the reason and an SSH request.
    @Test func whatDrawsNothingIsShown() {
        for code: UInt32 in [
            0x3164, 0x2800, 0x115F, 0x1160, 0xFFA0, 0xA0, 0x1680, 0x2003, 0x202F, 0x205F, 0x3000,
        ] {
            let mark = String(Character(Unicode.Scalar(code)!))
            let escape = "\\u{" + String(code, radix: 16, uppercase: true) + "}"
            #expect(AccessRequestPanelText.visible("a\(mark)b") == "a\(escape)b")
            let ssh = AccessRequest(
                id: "s", runId: "r-1", kind: .ssh, target: "a\(mark)b", reason: "c\(mark)d",
                source: .agent, raisedAt: 1)
            #expect(AccessRequestPanelText.sshKey(ssh) == "a\(escape)b")
            #expect(AccessRequestPanelText.sshServer(ssh) == "c\(escape)d")
            #expect(AccessRequestPanelText.reason(ssh) == "c\(escape)d")
        }
        #expect(AccessRequestPanelText.visible("a b \u{E9}\u{4F8B}") == "a b \u{E9}\u{4F8B}")
    }

    /// Root and the SSH key have a help text for every window, and a cut command says
    /// why "once" is missing.
    @Test func rootSaysWhatItGivesInEveryWindow() {
        var root = Self.request("r", raised: 1, kind: .root, reason: "/usr/bin/bash build.sh")
        #expect(AccessRequestPanelText.help(root) == AccessRequestPanelText.rootHelp)
        #expect(AccessRequestPanelText.warning(root) == nil)
        root.fullRoot = true
        #expect(AccessRequestPanelText.warning(root) == AccessRequestPanelText.fullRootWarning)
        root.reason = "/bin/echo x" + AccessRequest.cutMark
        #expect(!root.answers.contains(.once))
        #expect(
            AccessRequestPanelText.help(root)?.hasPrefix(AccessRequestPanelText.rootCutHelp)
                == true)
        #expect(AccessRequestPanelText.help(Self.request("h", raised: 1)) == nil)
    }
}
