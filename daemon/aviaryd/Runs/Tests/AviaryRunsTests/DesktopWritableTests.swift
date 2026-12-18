import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryRuns

/// The Desktop run's folders that Claude Desktop may change (desktop SSH plan, 9.4): the
/// request book's judgement of an absolute folder, the list in `desktop.json`, and what the next
/// run sends in `configureRun`.
@Suite(.serialized) struct DesktopWritableTests {
    // MARK: The request book

    private static let roots = ["/Users/test/Sites", "/Users/test/Notes"]

    private func policy(roots: [String]? = Self.roots) -> RunPolicyFacts {
        RunPolicyFacts(
            mode: .allowlist, forbidden: AccessRequestsTests.forbidden,
            protectedPaths: [".claude"], desktopRoots: roots, isDenied: { _, _ in false })
    }

    private func raise(
        _ target: String, policy: RunPolicyFacts, source: AccessRequestSource = .agent,
        port: Int? = nil
    ) -> AccessRequests.Raised {
        AccessRequests(clock: StandbyTestClock()).raise(
            AccessRequestsTests.request(target, kind: .path, port: port, source: source),
            policy: policy)
    }

    @Test func aFolderInsideARootIsAsked() {
        for target in ["/Users/test/Sites", "/Users/test/Sites/app", "/Users/test/Notes/a/b"] {
            let raised = raise(target, policy: policy())
            #expect(AccessRequestsTests.opened(raised)?.target == target, "\(target)")
        }
    }

    /// Negative: a folder outside every root, a name that only starts like a root, and an
    /// unclean path are refused.
    @Test func aFolderOutsideTheRootsIsRefused() {
        for target in [
            "/etc", "/", "/Users/test", "/Users/test/Sitesx", "/Users/test/Sitesx/a",
            "/Users/test/Other/Sites", "/Users/test/Sites/../Other", "/Users/test/Sites/./a",
            "/Users/test/Sites//a", "/Users/test/Sites/a\nb",
        ] {
            #expect(AccessRequestsTests.isRefused(raise(target, policy: policy())), "\(target)")
        }
    }

    /// Negative: any run that is not the Desktop run may not ask for an absolute folder, even a
    /// Direct mount run with protected paths.
    @Test func anotherRunMayNotAskForAnAbsoluteFolder() {
        let direct = policy(roots: nil)
        #expect(AccessRequestsTests.isRefused(raise("/Users/test/Sites/app", policy: direct)))
        let isolated = AccessRequestsTests.policy()
        #expect(AccessRequestsTests.isRefused(raise("/Users/test/Sites/app", policy: isolated)))
    }

    @Test func onlyTheAgentAsksAndWithNoPort() {
        let target = "/Users/test/Sites/app"
        #expect(AccessRequestsTests.isRefused(raise(target, policy: policy(), source: .gateway)))
        #expect(AccessRequestsTests.isRefused(raise(target, policy: policy(), port: 22)))
    }

    @Test func aRelativePathStillWorksForTheDesktopRun() {
        let raised = raise(".claude/settings.json", policy: policy())
        #expect(AccessRequestsTests.opened(raised)?.target == ".claude")
    }

    // MARK: The list in desktop.json

    private func file(_ home: DesktopRunTests.Home) -> String { home.path + "-desktop.json" }

    private func object(_ home: DesktopRunTests.Home) throws -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: file(home)) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func add(
        _ folder: String, _ home: DesktopRunTests.Home, roots: [String]
    ) -> AviaryError? {
        do {
            try DesktopRun.addWritable(folder, within: roots, setup: DesktopRunTests.setup(home))
            return nil
        } catch { return error }
    }

    @Test func alwaysIsStoredOnceAndRemoved() throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Sites/lib"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let root = home.path + "/Sites"
        #expect(add(root + "/app", home, roots: [root]) == nil)
        #expect(add(root + "/app", home, roots: [root]) == nil)
        #expect(add(root + "/lib", home, roots: [root]) == nil)
        #expect(try object(home)?["writable"] as? [String] == [root + "/app", root + "/lib"])
        // No roots key: the default list still applies.
        #expect(try DesktopRun.settingsRoots(file: file(home)) == nil)
        try DesktopRun.removeWritable(root + "/app", setup: DesktopRunTests.setup(home))
        #expect(try object(home)?["writable"] as? [String] == [root + "/lib"])
        try DesktopRun.removeWritable(root + "/nothing", setup: DesktopRunTests.setup(home))
        try DesktopRun.removeWritable(root + "/lib", setup: DesktopRunTests.setup(home))
        #expect(!FileManager.default.fileExists(atPath: file(home)))
    }

    /// Negative: each refused folder writes nothing.
    @Test func aFolderThatIsNotAllowedIsNotStored() throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Other"], files: ["Sites/file"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        try home.link("Sites/link", to: home.path + "/Other")
        let root = home.path + "/Sites"
        for (folder, why) in [
            (home.path + "/Other", "outside the roots"), (root + "x", "a name prefix only"),
            ("Sites/app", "relative"), (root + "/../Other", "a .. part"),
            (root + "/", "a trailing slash"), (root + "/file", "a file"),
            (root + "/link", "a link to a folder"), (root + "/missing", "not there"),
            ("/", "the root of the disk"),
        ] {
            #expect(add(folder, home, roots: [root])?.code == .shareRefused, "\(why)")
        }
        #expect(try object(home) == nil)
    }

    @Test func theListHoldsAtMost64Folders() throws {
        let names = (0..<65).map { "Sites/d\($0)" }
        let home = try DesktopRunTests.Home(folders: names)
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let root = home.path + "/Sites"
        for index in 0..<64 { #expect(add(root + "/d\(index)", home, roots: [root]) == nil) }
        #expect(add(root + "/d64", home, roots: [root])?.code == .shareRefused)
        #expect((try object(home)?["writable"] as? [String])?.count == 64)
    }

    /// Negative: a file whose `writable` is not a list of clean absolute folders stops the run.
    @Test func aBrokenWritableListIsRefused() throws {
        let home = try DesktopRunTests.Home()
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let many = (0..<65).map { "\"/a/d\($0)\"" }.joined(separator: ",")
        for text in [
            "{\"writable\": \"/a\"}", "{\"writable\": [\"relative\"]}", "{\"writable\": [1]}",
            "{\"writable\": [\"/a/../b\"]}", "{\"writable\": [\"/\"]}", "{\"writable\": [\(many)]}",
            "{}",
        ] {
            try Data(text.utf8).write(to: URL(fileURLWithPath: file(home)))
            #expect(throws: AviaryError.self, "\(text.prefix(40))") {
                try DesktopRun.settings(file: file(home))
            }
        }
    }

    @Test func savingTheRootsKeepsTheWritableFoldersInsideThem() throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Notes/n"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let sites = home.path + "/Sites"
        let notes = home.path + "/Notes"
        #expect(add(sites + "/app", home, roots: [sites]) == nil)
        #expect(add(notes + "/n", home, roots: [notes]) == nil)
        try DesktopRun.save(
            roots: [sites], setup: DesktopRunTests.setup(home), accept: { (_: String) in })
        #expect(try object(home)?["roots"] as? [String] == [sites])
        #expect(try object(home)?["writable"] as? [String] == [sites + "/app"])
        try DesktopRun.save(
            roots: [], setup: DesktopRunTests.setup(home), accept: { (_: String) in })
        #expect(try object(home)?["roots"] == nil)
        #expect(try object(home)?["writable"] as? [String] == [sites + "/app"])
    }

    @Test func eachRootGetsOnlyTheFoldersInsideIt() throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Notes/n"])
        let sites = home.path + "/Sites"
        let notes = home.path + "/Notes"
        let listed = [sites + "/app", notes + "/n", sites + "/gone", home.path + "/Elsewhere"]
        let byRoot = DesktopRun.writable(for: [sites, notes], listed: listed)
        #expect(byRoot == [[sites + "/app"], [notes + "/n"]])
    }

    // MARK: The next run

    private func configure(_ w: World) -> ConfigureRun? {
        for message in w.vms.firstChannels?.sent ?? [] {
            if case .configureRun(let configure) = message { return configure }
        }
        return nil
    }

    @Test func aStoredFolderIsSentWritableAndOthersAreNot() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Sites/lib", "Notes"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let sites = home.path + "/Sites"
        let text = "{\"writable\": [\"\(sites)/app\", \"\(home.path)/Elsewhere\"]}"
        try Data(text.utf8).write(to: URL(fileURLWithPath: file(home)))
        let w = DesktopRunTests.world(home, first: "Notes")
        let id = try await w.coordinator.ensureDesktopRun()
        let sent = try #require(configure(w))
        let byRoot = Dictionary(uniqueKeysWithValues: sent.directRoots.map { ($0.mountPath, $0) })
        #expect(byRoot[sites]?.writable == [sites + "/app"])
        #expect(byRoot[home.path + "/Notes"]?.writable == nil)
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func alwaysFromTheRunningDesktopRunIsKeptForTheNextOne() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Notes"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let sites = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Notes")
        let id = try await w.coordinator.ensureDesktopRun()
        #expect(await w.coordinator.desktopRunRoots(id)?.contains(sites) == true)
        // Negative: a folder outside the run's roots, and a run that is not the Desktop run.
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.addDesktopWritable(run: id, folder: "/etc")
        }
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.addDesktopWritable(
                run: RunID(generator: ULIDGenerator()), folder: sites + "/app")
        }
        #expect(try await w.coordinator.desktopWritable().isEmpty)
        try await w.coordinator.addDesktopWritable(run: id, folder: sites + "/app")
        #expect(try await w.coordinator.desktopWritable() == [sites + "/app"])
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        // The next Desktop run sends it.
        let next = DesktopRunTests.world(home, first: "Notes")
        let nextID = try await next.coordinator.ensureDesktopRun()
        let sent = try #require(configure(next))
        #expect(sent.directRoots.first { $0.mountPath == sites }?.writable == [sites + "/app"])
        for guest in next.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] {
            Darwin.close(guest)
        }
        next.agentExits()
        _ = await next.coordinator.end(of: nextID)
    }

    @Test func removeTakesItOutOfTheNextRun() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites/app", "Notes"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let sites = home.path + "/Sites"
        try Data("{\"writable\": [\"\(sites)/app\"]}".utf8)
            .write(to: URL(fileURLWithPath: file(home)))
        let w = DesktopRunTests.world(home, first: "Notes")
        try await w.coordinator.removeDesktopWritable(sites + "/app")
        #expect(try await w.coordinator.desktopWritable().isEmpty)
        let id = try await w.coordinator.ensureDesktopRun()
        let sent = try #require(configure(w))
        #expect(sent.directRoots.allSatisfy { $0.writable == nil })
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }
}
