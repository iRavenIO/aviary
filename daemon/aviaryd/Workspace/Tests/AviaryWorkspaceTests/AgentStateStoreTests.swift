import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// A temporary data folder; nothing here touches the real `~/.aviary` or Application Support.
private struct Root {
    let base: String
    let data: String
    let outside: String
    let store: AgentStateStore

    init(limits: AgentStateLimits = .standard) throws {
        let raw = NSTemporaryDirectory() + "aviary-state-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        data = base + "/data"
        outside = base + "/outside"
        for folder in [data, outside] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
        store = AgentStateStore(storageRoot: data, limits: limits)
    }

    var folder: String { data + "/projects/web-abc123/agent-state/claude-code" }
    var stateFile: String { folder + "/state.bin" }

    func remove() { try? FileManager.default.removeItem(atPath: base) }

    func entries(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }
}

@Suite struct AgentStateStoreTests {
    static let persist = ["~/.claude/projects", "~/.claude/todos"]
    static let project = "web-abc123"
    static let agent = "claude-code"
    static let when = Date(timeIntervalSince1970: 1_790_000_000)

    private func save(
        _ root: Root, _ files: [(String, UInt32, Data)], now: Date = when
    ) throws -> AgentStateSummary {
        let save = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist, now: now)
        var total: UInt64 = 0
        for (path, mode, bytes) in files {
            try save.file(
                AgentStateFileHeader(path: path, mode: mode, byteCount: UInt64(bytes.count)))
            try save.bytes(bytes)
            total += UInt64(bytes.count)
        }
        return try save.finish(count: UInt64(files.count), totalBytes: total)
    }

    private func load(_ root: Root) throws -> AgentStateLoad {
        try root.store.load(projectID: Self.project, agentID: Self.agent, persist: Self.persist)
    }

    private func events(_ root: Root, chunk: Int = 256 << 10) throws -> [AgentStateEvent] {
        guard case .ready(let snapshot) = try load(root) else {
            Issue.record("no ready state")
            return []
        }
        var out: [AgentStateEvent] = []
        try snapshot.send(chunkBytes: chunk) { out.append($0) }
        return out
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        _ = lstat(path, &info)
        return info.st_mode & 0o7777
    }

    @Test func savesAndLoadsTheRecordsAsSent() throws {
        let root = try Root()
        defer { root.remove() }
        guard case .none = try load(root) else {
            Issue.record("state before any save")
            return
        }
        let first = Data("hello".utf8)
        let summary = try save(
            root,
            [(".claude/projects/p/s.jsonl", 0o600, first), (".claude/todos/t.json", 0o644, Data())])
        #expect(summary == AgentStateSummary(fileCount: 2, totalBytes: 5, savedAt: Self.when))
        #expect(mode(root.stateFile) == 0o600)
        #expect(mode(root.folder) == 0o700)
        #expect(root.entries(root.folder) == ["state.bin"])
        let got = try events(root, chunk: 2)
        #expect(
            got == [
                .file(.init(path: ".claude/projects/p/s.jsonl", mode: 0o600, byteCount: 5)),
                .bytes(Data("he".utf8)), .bytes(Data("ll".utf8)), .bytes(Data("o".utf8)),
                .file(.init(path: ".claude/todos/t.json", mode: 0o644, byteCount: 0)),
                .end(count: 2, totalBytes: 5),
            ])
        guard case .ready(let snapshot) = try load(root) else {
            Issue.record("no ready state")
            return
        }
        #expect(snapshot.summary.savedAt == Self.when)
    }

    @Test func bannerLineGivesSizeAndTime() {
        let summary = AgentStateSummary(fileCount: 3, totalBytes: 2_500_000, savedAt: Self.when)
        let line = summary.bannerLine(timeZone: TimeZone(identifier: "UTC")!)
        #expect(line.hasPrefix("Saved agent state restored: "))
        #expect(line.contains("MB"))
        #expect(line.hasSuffix(", saved 2026-09-21 14:13."))
    }

    @Test func aRefusedSaveHalfWayLeavesTheEarlierState() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        let before = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))

        let save = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        try save.file(.init(path: ".claude/todos/b", mode: 0o600, byteCount: 3))
        try save.bytes(Data("new".utf8))
        #expect(root.entries(root.folder).count == 2)  // state.bin and the temporary file
        #expect(throws: AviaryError.self) {
            try save.file(.init(path: "../../escape", mode: 0o600, byteCount: 0))
        }
        // The save has stopped: nothing more is taken and the temporary file is gone.
        #expect(throws: AviaryError.self) { try save.finish(count: 1, totalBytes: 3) }
        #expect(root.entries(root.folder) == ["state.bin"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.stateFile)) == before)
        #expect(FileManager.default.fileExists(atPath: root.base + "/escape") == false)
    }

    @Test func aSaveWithAWrongEndLeavesTheEarlierState() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        let before = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        let save = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        try save.file(.init(path: ".claude/todos/b", mode: 0o600, byteCount: 3))
        try save.bytes(Data("new".utf8))
        #expect(throws: AviaryError.self) { try save.finish(count: 1, totalBytes: 4) }
        #expect(root.entries(root.folder) == ["state.bin"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.stateFile)) == before)
    }

    /// A save in which a file is the folder of another is refused, in either
    /// order, and the earlier state stays.
    @Test(arguments: [
        [".claude/todos/x/y", ".claude/todos/x"], [".claude/todos/x", ".claude/todos/x/y"],
    ])
    func aSaveWithAFileAboveAnotherLeavesTheEarlierState(_ paths: [String]) throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        let before = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        #expect(throws: AviaryError.self) {
            _ = try save(root, paths.map { ($0, 0o600, Data()) })
        }
        #expect(root.entries(root.folder) == ["state.bin"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.stateFile)) == before)
    }

    /// After the guest refused a restore, the state is set aside.
    @Test func aStateTheGuestCouldNotRestoreIsSetAside() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        let stored = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        guard case .ready(let snapshot) = try load(root) else {
            Issue.record("no ready state")
            return
        }
        let note = root.store.setAsideAfterFailedRestore(
            projectID: Self.project, agentID: Self.agent, file: snapshot.file, reason: "r")
        #expect(note.contains("set aside as state.bad"))
        #expect(note.contains("The next run starts without a saved state"))
        #expect(root.entries(root.folder) == ["state.bad"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.folder + "/state.bad")) == stored)
        guard case .none = try load(root) else {
            Issue.record("a state after it was set aside")
            return
        }
    }

    /// A newer state that another run saved after the load is not set aside.
    @Test func aNewerStateIsNotSetAside() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        guard case .ready(let snapshot) = try load(root) else {
            Issue.record("no ready state")
            return
        }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("new".utf8))])
        let newer = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        let note = root.store.setAsideAfterFailedRestore(
            projectID: Self.project, agentID: Self.agent, file: snapshot.file, reason: "r")
        #expect(note.contains("newer saved state"))
        #expect(root.entries(root.folder) == ["state.bin"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.stateFile)) == newer)
    }

    /// A save that renames its new state while a set-aside has checked the
    /// old one waits for the set-aside. The new state stays `state.bin`; only the old one
    /// becomes `state.bad`. Without the lock the save's rename lands between the check and
    /// the rename, and the new state is set aside.
    @Test(arguments: [false, true])
    func aSaveCannotRenameBetweenTheCheckAndTheRenameOfASetAside(_ damaged: Bool) throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        let old = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        let snapshot: AgentStateSnapshot? = try {
            guard !damaged, case .ready(let ready) = try load(root) else { return nil }
            return ready
        }()
        let begun = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist, now: Self.when)
        let pending = PendingSave(begun)
        try pending.save.file(
            AgentStateFileHeader(path: ".claude/todos/a", mode: 0o600, byteCount: 3))
        try pending.save.bytes(Data("new".utf8))
        var store = root.store
        store.beforeSetAsideRename = {
            pending.start()
            // The save runs now; with the lock it waits until the set-aside is done.
            _ = pending.done.wait(timeout: .now() + .milliseconds(300))
        }
        if let snapshot {
            _ = store.setAsideAfterFailedRestore(
                projectID: Self.project, agentID: Self.agent, file: snapshot.file, reason: "r")
        } else {
            // A damaged state is set aside by the load.
            try Data("AVIARYST-broken".utf8).write(to: URL(fileURLWithPath: root.stateFile))
            _ = try store.load(projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        }
        #expect(pending.done.wait(timeout: .now() + .seconds(5)) == .success)
        #expect(pending.error == nil)
        #expect(root.entries(root.folder) == ["state.bad", "state.bin"])
        let bin = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        #expect(bin != old)
        if !damaged {
            #expect(try Data(contentsOf: URL(fileURLWithPath: root.folder + "/state.bad")) == old)
        }
        guard case .ready = try load(root) else {
            Issue.record("the new state is not ready")
            return
        }
    }

    @Test func anAbandonedOrDroppedSaveLeavesTheEarlierState() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("old".utf8))])
        do {
            let save = try root.store.beginSave(
                projectID: Self.project, agentID: Self.agent, persist: Self.persist)
            try save.file(.init(path: ".claude/todos/b", mode: 0o600, byteCount: 3))
            // Dropped without finish, as when the guest goes away.
        }
        #expect(root.entries(root.folder) == ["state.bin"])
        let got = try events(root)
        #expect(got.first == .file(.init(path: ".claude/todos/a", mode: 0o600, byteCount: 3)))
    }

    @Test func aSaveOverALimitIsRefusedAsAWhole() throws {
        let limits = AgentStateLimits(
            maxFiles: 2, maxFileBytes: 4, maxTotalBytes: 6, maxPathBytes: 1_024)
        let root = try Root(limits: limits)
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("1234".utf8))])
        #expect(throws: AviaryError.self) {
            _ = try save(root, [(".claude/todos/a", 0o600, Data("12345".utf8))])
        }
        #expect(throws: AviaryError.self) {
            _ = try save(
                root,
                [
                    (".claude/todos/a", 0o600, Data("1234".utf8)),
                    (".claude/todos/b", 0o600, Data("123".utf8)),
                ])
        }
        #expect(throws: AviaryError.self) {
            _ = try save(
                root,
                [
                    (".claude/todos/a", 0o600, Data()), (".claude/todos/b", 0o600, Data()),
                    (".claude/todos/c", 0o600, Data()),
                ])
        }
        #expect(root.entries(root.folder) == ["state.bin"])
        let got = try events(root)
        #expect(got.last == .end(count: 1, totalBytes: 4))
    }

    @Test func ofTwoSavesAtOnceTheSecondTakesInTheFirst() throws {
        let root = try Root()
        defer { root.remove() }
        let early = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        let late = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        try late.file(.init(path: ".claude/todos/late", mode: 0o600, byteCount: 0))
        try early.file(.init(path: ".claude/todos/early", mode: 0o600, byteCount: 0))
        try late.finish(count: 1, totalBytes: 0)
        let summary = try early.finish(count: 1, totalBytes: 0)
        #expect(summary.fileCount == 2)
        let got = try events(root)
        #expect(
            got == [
                .file(.init(path: ".claude/todos/early", mode: 0o600, byteCount: 0)),
                .file(.init(path: ".claude/todos/late", mode: 0o600, byteCount: 0)),
                .end(count: 2, totalBytes: 0),
            ])
        #expect(root.entries(root.folder) == ["state.bin"])
    }

    @Test func aDamagedStoredFileBecomesStateBad() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("hello".utf8))])
        let good = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        // A flipped byte in the file's bytes, a cut file, bytes after the end, and a header
        // claiming a huge path.
        var flipped = good
        flipped[flipped.count - 50] ^= 0x01
        var hugePath = good
        hugePath.replaceSubrange(13..<17, with: [0xFF, 0xFF, 0xFF, 0x7F])
        for damaged in [flipped, good.prefix(good.count - 1), good + Data([0]), hugePath, Data()] {
            try damaged.write(to: URL(fileURLWithPath: root.stateFile))
            guard case .damaged(let warning) = try load(root) else {
                Issue.record("damaged file was accepted")
                continue
            }
            #expect(warning.contains("state.bad"))
            #expect(root.entries(root.folder) == ["state.bad"])
            #expect(
                try Data(contentsOf: URL(fileURLWithPath: root.folder + "/state.bad")) == damaged)
            guard case .none = try load(root) else {
                Issue.record("state after it was set aside")
                continue
            }
        }
    }

    @Test func aStoredFileOutsideTodaysPersistEntriesIsDamaged() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("x".utf8))])
        let narrowed = try root.store.load(
            projectID: Self.project, agentID: Self.agent, persist: ["~/.claude/projects"])
        guard case .damaged = narrowed else {
            Issue.record("a record outside the persist entries was accepted")
            return
        }
        #expect(root.entries(root.folder) == ["state.bad"])
    }

    @Test func aLinkInPlaceOfTheFileIsNotFollowed() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/a", 0o600, Data("x".utf8))])
        let target = root.outside + "/secret"
        let secret = try Data(contentsOf: URL(fileURLWithPath: root.stateFile))
        try secret.write(to: URL(fileURLWithPath: target))
        try FileManager.default.removeItem(atPath: root.stateFile)
        try FileManager.default.createSymbolicLink(
            atPath: root.stateFile, withDestinationPath: target)

        guard case .damaged(let warning) = try load(root) else {
            Issue.record("a link was read as the state")
            return
        }
        #expect(warning.contains("link"))
        #expect(root.entries(root.folder) == ["state.bad"])

        // A save over a link replaces the link and never writes through it.
        try FileManager.default.removeItem(atPath: root.folder + "/state.bad")
        try FileManager.default.createSymbolicLink(
            atPath: root.stateFile, withDestinationPath: target)
        _ = try save(root, [(".claude/todos/b", 0o600, Data("new".utf8))])
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == secret)
        var info = stat()
        #expect(lstat(root.stateFile, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFREG)
    }

    @Test(arguments: [
        "projects", "projects/web-abc123", "projects/web-abc123/agent-state",
        "projects/web-abc123/agent-state/claude-code",
    ])
    func aLinkInPlaceOfAFolderIsRefused(_ part: String) throws {
        let root = try Root()
        defer { root.remove() }
        let linked = root.data + "/" + part
        try FileManager.default.createDirectory(
            atPath: (linked as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: linked, withDestinationPath: root.outside)

        #expect(throws: AviaryError.self) {
            _ = try save(root, [(".claude/todos/a", 0o600, Data("x".utf8))])
        }
        #expect(throws: AviaryError.self) { _ = try load(root) }
        #expect(root.entries(root.outside) == [])
    }

    @Test func aLinkAsTheDataFolderIsRefused() throws {
        let root = try Root()
        defer { root.remove() }
        let link = root.base + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root.outside)
        let store = AgentStateStore(storageRoot: link)
        #expect(throws: AviaryError.self) {
            _ = try store.beginSave(
                projectID: Self.project, agentID: Self.agent, persist: Self.persist)
        }
        #expect(root.entries(root.outside) == [])
    }

    @Test(arguments: ["..", ".", "", "a/b", "../x", "a\u{0}b"])
    func idsMustBePlainNames(_ id: String) throws {
        let root = try Root()
        defer { root.remove() }
        #expect(throws: AviaryError.self) {
            _ = try root.store.beginSave(projectID: id, agentID: Self.agent, persist: Self.persist)
        }
        #expect(throws: AviaryError.self) {
            _ = try root.store.load(projectID: Self.project, agentID: id, persist: Self.persist)
        }
    }
}

extension AgentStateStoreTests {
    @Test func openingTheStoreRemovesOldTemporaryFilesAndKeepsYoungOnes() throws {
        let root = try Root()
        defer { root.remove() }
        _ = try save(root, [(".claude/todos/t.json", 0o600, Data("x".utf8))])
        let old = root.folder + "/" + AgentStateStore.temporaryPrefix + "old"
        let young = root.folder + "/" + AgentStateStore.temporaryPrefix + "young"
        let linked = root.folder + "/" + AgentStateStore.temporaryPrefix + "link"
        let outsideFile = root.outside + "/kept"
        for path in [old, young, outsideFile] {
            #expect(FileManager.default.createFile(atPath: path, contents: Data("t".utf8)))
        }
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: outsideFile)
        let hourAgo = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes(
            [.modificationDate: hourAgo], ofItemAtPath: old)
        guard case .ready(let snapshot) = try load(root) else {
            Issue.record("the state did not load")
            return
        }
        snapshot.close()
        let names = root.entries(root.folder)
        #expect(!names.contains(AgentStateStore.temporaryPrefix + "old"))
        #expect(names.contains(AgentStateStore.temporaryPrefix + "young"))
        // A link is never followed or removed, and its target stays.
        #expect(names.contains(AgentStateStore.temporaryPrefix + "link"))
        #expect(FileManager.default.fileExists(atPath: outsideFile))
        #expect(names.contains("state.bin"))
    }
}

// MARK: a file entry and the sweep at start

extension AgentStateStoreTests {
    /// A `persist` entry that names a file: the guest sends a record whose path equals the
    /// entry. It goes through the bulk receiver and the store, and loads back.
    @Test func aFileEntryIsSavedAndRestoredThroughReceiverAndStore() throws {
        let root = try Root()
        defer { root.remove() }
        let persist = ["~/.claude.json", "~/.claude/todos"]
        let files: [(String, Data)] = [
            (".claude.json", Data("{}".utf8)), (".claude/todos/t.json", Data("[]".utf8)),
        ]
        var receiver = BulkReceiver(persist: persist)
        let save = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: persist, now: Self.when)
        var total = 0
        for (path, bytes) in files {
            try receiver.take(.file(path: path, mode: 0o600, size: bytes.count))
            try receiver.take(.data(Array(bytes)))
            try save.file(
                AgentStateFileHeader(path: path, mode: 0o600, byteCount: UInt64(bytes.count)))
            try save.bytes(bytes)
            total += bytes.count
        }
        try receiver.take(.end(files: files.count, bytes: total, skipped: 0))
        try receiver.finish()
        _ = try save.finish(count: UInt64(files.count), totalBytes: UInt64(total))

        guard
            case .ready(let snapshot) = try root.store.load(
                projectID: Self.project, agentID: Self.agent, persist: persist)
        else {
            Issue.record("the state with a file entry did not load")
            return
        }
        var paths: [String] = []
        try snapshot.send { event in
            if case .file(let header) = event { paths.append(header.path) }
        }
        #expect(paths == files.map(\.0))
    }

    /// Ages a file by an hour.
    private func age(_ path: String) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: path)
    }

    @Test func theSweepRemovesOldTemporaryFilesInEveryAgentStateFolder() throws {
        let root = try Root()
        defer { root.remove() }
        let folders = [
            root.data + "/projects/p1/agent-state/claude-code",
            root.data + "/projects/p1/agent-state/codex",
            root.data + "/projects/p2/agent-state/claude-code",
        ]
        let prefix = AgentStateStore.temporaryPrefix
        for folder in folders {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
            for name in [prefix + "old", prefix + "young", "state.bin", "notes.tmp-old"] {
                #expect(
                    FileManager.default.createFile(
                        atPath: folder + "/" + name, contents: Data("t".utf8)))
            }
            for name in [prefix + "old", "state.bin", "notes.tmp-old"] {
                try age(folder + "/" + name)
            }
        }
        AgentStateStore.sweepLeftovers(dataRoot: URL(fileURLWithPath: root.data))
        for folder in folders {
            #expect(root.entries(folder) == ["notes.tmp-old", "state.bin", prefix + "young"])
        }
    }

    /// No link is followed: not the data folder, `projects`, a project, `agent-state` or an
    /// agent folder. Old temporary files behind each link stay.
    @Test func theSweepFollowsNoLink() throws {
        let root = try Root()
        defer { root.remove() }
        let prefix = AgentStateStore.temporaryPrefix
        // A target that looks like an agent-state tree, outside the data folder.
        let target = root.outside + "/projects/p/agent-state/a"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        for folder in [target, root.outside] {
            let old = folder + "/" + prefix + "old"
            #expect(FileManager.default.createFile(atPath: old, contents: Data("t".utf8)))
            try age(old)
        }
        let fm = FileManager.default
        // The data folder itself a link.
        let linkedRoot = root.base + "/linked-data"
        try fm.createSymbolicLink(atPath: linkedRoot, withDestinationPath: root.outside)
        AgentStateStore.sweepLeftovers(dataRoot: URL(fileURLWithPath: linkedRoot))
        // `projects`, a project, `agent-state` and an agent folder each a link.
        try fm.createSymbolicLink(
            atPath: root.data + "/projects", withDestinationPath: root.outside + "/projects")
        AgentStateStore.sweepLeftovers(dataRoot: URL(fileURLWithPath: root.data))
        try fm.removeItem(atPath: root.data + "/projects")
        try fm.createDirectory(
            atPath: root.data + "/projects/q/agent-state", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.data + "/projects/p", withDestinationPath: root.outside + "/projects/p")
        try fm.createSymbolicLink(
            atPath: root.data + "/projects/r", withDestinationPath: root.outside + "/projects/p")
        try fm.createSymbolicLink(
            atPath: root.data + "/projects/q/agent-state/a", withDestinationPath: target)
        try fm.createDirectory(
            atPath: root.data + "/projects/s", withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: root.data + "/projects/s/agent-state",
            withDestinationPath: root.outside + "/projects/p/agent-state")
        AgentStateStore.sweepLeftovers(dataRoot: URL(fileURLWithPath: root.data))
        #expect(root.entries(target) == [prefix + "old"])
        #expect(root.entries(root.outside).contains(prefix + "old"))
    }

    @Test func theSweepDoesNotFailWithoutAFolder() {
        AgentStateStore.sweepLeftovers(
            dataRoot: URL(fileURLWithPath: NSTemporaryDirectory() + "aviary-none-\(UUID())"))
    }
}

/// A save whose `finish` runs on a thread of its own, started from a test hook.
private final class PendingSave: @unchecked Sendable {
    let save: AgentStateSave
    let done = DispatchSemaphore(value: 0)
    private(set) var error: (any Error)?

    init(_ save: AgentStateSave) { self.save = save }

    func start() {
        Thread.detachNewThread {
            do {
                try self.save.finish(count: 1, totalBytes: 3)
            } catch {
                self.error = error
            }
            self.done.signal()
        }
    }
}
