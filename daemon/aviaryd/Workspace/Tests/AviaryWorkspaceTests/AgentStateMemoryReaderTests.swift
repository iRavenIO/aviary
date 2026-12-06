import AviaryKit
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// The sealed state memory reader (design C72, task K1). Every test works in a temporary data
/// folder; nothing here touches the real `~/.aviary` or Application Support.
@Suite struct AgentStateMemoryReaderTests {
    static let persist = ["~/.claude/projects", "~/.claude/todos"]
    static let memory = [".claude/CLAUDE.md", ".claude/projects"]
    static let project = "web-abc123"
    static let agent = "claude-code"

    private struct Root {
        let base: String
        let store: AgentStateStore
        init() throws {
            let raw = NSTemporaryDirectory() + "aviary-memory-\(UUID().uuidString)"
            try FileManager.default.createDirectory(
                atPath: raw + "/data", withIntermediateDirectories: true)
            base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            store = AgentStateStore(storageRoot: base + "/data")
        }
        var folder: String { base + "/data/projects/web-abc123/agent-state/claude-code" }
        var stateFile: String { folder + "/state.bin" }
        func remove() { try? FileManager.default.removeItem(atPath: base) }
        /// Every path below the base, to show the reader wrote nothing.
        func tree() -> [String] {
            (FileManager.default.subpaths(atPath: base) ?? []).sorted()
        }
    }

    private func save(_ root: Root, _ files: [(String, Data)]) throws {
        let save = try root.store.beginSave(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist,
            now: Date(timeIntervalSince1970: 1_790_000_000))
        var total: UInt64 = 0
        for (path, bytes) in files {
            try save.file(
                AgentStateFileHeader(path: path, mode: 0o600, byteCount: UInt64(bytes.count)))
            try save.bytes(bytes)
            total += UInt64(bytes.count)
        }
        _ = try save.finish(count: UInt64(files.count), totalBytes: total)
    }

    /// A stored state written by hand, with a correct hash, so a refusal comes from the record
    /// itself and not from the checksum.
    private func raw(_ files: [(String, Data)]) -> Data {
        func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            withUnsafeBytes(of: value.littleEndian) { Array($0) }
        }
        var out = Array("AVIARYST".utf8) + le(UInt32(1))
        var total: UInt64 = 0
        for (path, bytes) in files {
            out +=
                [1] + le(UInt32(path.utf8.count)) + Array(path.utf8) + le(UInt32(0o600))
                + le(UInt64(bytes.count)) + Array(bytes)
            total += UInt64(bytes.count)
        }
        out += [2] + le(UInt64(files.count)) + le(total) + le(Int64(1))
        out += Array(SHA256.hash(data: out))
        return Data(out)
    }

    private func read(_ root: Root, only: String? = nil, maxFileBytes: Int = 65_536) throws
        -> AgentStateMemory?
    {
        try AgentStateMemoryReader(store: root.store, maxFileBytes: maxFileBytes).read(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist,
            memoryPaths: Self.memory, only: only)
    }

    @Test func readsOnlyTheMemoryEntries() throws {
        let root = try Root()
        defer { root.remove() }
        try save(
            root,
            [
                (".claude/projects/-work-p/memory/MEMORY.md", Data("# Notes\n".utf8)),
                (".claude/projects/-work-p/session.jsonl", Data("{\"secret\":1}".utf8)),
                (".claude/todos/a.json", Data("[]".utf8)),
                (".claude/projects/-work-p/memory/topic.md", Data("x".utf8)),
            ])
        let before = root.tree()
        let memory = try #require(try read(root))
        #expect(
            memory.files.map(\.path) == [
                ".claude/projects/-work-p/memory/MEMORY.md",
                ".claude/projects/-work-p/memory/topic.md",
            ])
        #expect(memory.files[0].bytes == Data("# Notes\n".utf8))
        let one = try #require(try read(root, only: ".claude/projects/-work-p/memory/topic.md"))
        #expect(one.files.map(\.path) == [".claude/projects/-work-p/memory/topic.md"])
        #expect(root.tree() == before)
    }

    /// Security negative: a memory path with ESC is left out and counted, and the rest of the
    /// state is still listed.
    @Test func aPathWithAControlCharacterIsLeftOut() throws {
        let root = try Root()
        defer { root.remove() }
        try raw([
            (".claude/projects/p/memory/a.md", Data("a".utf8)),
            (".claude/projects/p/memory/\u{1B}[31mred.md", Data("b".utf8)),
        ]).write(to: URL(fileURLWithPath: try makeFolder(root)))
        let memory = try #require(try read(root))
        #expect(memory.files.map(\.path) == [".claude/projects/p/memory/a.md"])
        #expect(memory.leftOut == 1)
    }

    /// The cache answers a second read without parsing again, and a saved state is read anew.
    @Test func theCacheFollowsTheStateFile() throws {
        let root = try Root()
        defer { root.remove() }
        try save(root, [(".claude/projects/p/memory/a.md", Data("one".utf8))])
        let cache = AgentStateMemoryCache(maxEntries: 2)
        let reader = AgentStateMemoryReader(store: root.store, cache: cache)
        func read() throws -> AgentStateMemory? {
            try reader.read(
                projectID: Self.project, agentID: Self.agent, persist: Self.persist,
                memoryPaths: Self.memory)
        }
        #expect(try read()?.files.first?.bytes == Data("one".utf8))
        #expect(cache.count == 1)
        #expect(try read()?.files.first?.bytes == Data("one".utf8))
        #expect(cache.count == 1 && cache.hits == 1)
        try save(root, [(".claude/projects/p/memory/a.md", Data("two".utf8))])
        #expect(try read()?.files.first?.bytes == Data("two".utf8))
        #expect(cache.hits == 1)
        // The bound holds: two entries at most.
        _ = try reader.read(
            projectID: Self.project, agentID: Self.agent, persist: Self.persist,
            memoryPaths: Self.memory, only: ".claude/projects/p/memory/a.md")
        #expect(cache.count == 2)
    }

    /// The state folder, made the way a save makes it, and the state file's path.
    private func makeFolder(_ root: Root) throws -> String {
        try save(root, [])
        return root.stateFile
    }

    @Test func noStateIsNil() throws {
        let root = try Root()
        defer { root.remove() }
        #expect(try read(root) == nil)
        #expect(root.tree() == ["data"])
    }

    /// Security negative: a file over the bound is cut, not read whole.
    @Test func aHugeFileIsCut() throws {
        let root = try Root()
        defer { root.remove() }
        let big = Data(repeating: 0x61, count: 300_000)
        try save(root, [(".claude/projects/p/memory/big.md", big)])
        let file = try #require(try read(root, maxFileBytes: 1_000)?.files.first)
        #expect(file.bytes.count == 1_000)
        #expect(file.sizeBytes == 300_000)
        #expect(file.truncated)
    }

    /// Security negative: records with `..`, an absolute path, a path outside the persist
    /// entries or a wrong hash are refused as a whole, and nothing is written or set aside.
    @Test(arguments: ["../escape.md", "/etc/x.md", ".claude/projects/../../x.md", ".ssh/x.md"])
    func aBadPathIsRefused(_ path: String) throws {
        let root = try Root()
        defer { root.remove() }
        try save(root, [(".claude/projects/p/memory/a.md", Data("a".utf8))])
        let state = raw([
            (".claude/projects/p/memory/a.md", Data("a".utf8)), (path, Data("b".utf8)),
        ])
        try state.write(to: URL(fileURLWithPath: root.stateFile))
        let before = root.tree()
        #expect(throws: AviaryError.self) { _ = try read(root) }
        #expect(root.tree() == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: root.stateFile)) == state)
    }

    @Test func aBadHashIsRefused() throws {
        let root = try Root()
        defer { root.remove() }
        var state = raw([(".claude/projects/p/memory/a.md", Data("hello".utf8))])
        state[state.count - 40] ^= 0x01
        try FileManager.default.createDirectory(
            atPath: root.folder, withIntermediateDirectories: true)
        try state.write(to: URL(fileURLWithPath: root.stateFile))
        let before = root.tree()
        #expect(throws: AviaryError.self) { _ = try read(root) }
        #expect(root.tree() == before)
        // The hand-made state with a good hash is read, so the hash is what refused it.
        try raw([(".claude/projects/p/memory/a.md", Data("hello".utf8))])
            .write(to: URL(fileURLWithPath: root.stateFile))
        #expect(try read(root)?.files.count == 1)
    }

    /// Security negative: a link in place of the state file or of a folder is not followed.
    @Test func aLinkIsNotFollowed() throws {
        let root = try Root()
        defer { root.remove() }
        let outside = root.base + "/outside.bin"
        try raw([(".claude/projects/p/memory/a.md", Data("secret".utf8))])
            .write(to: URL(fileURLWithPath: outside))
        try FileManager.default.createDirectory(
            atPath: root.folder, withIntermediateDirectories: true)
        #expect(symlink(outside, root.stateFile) == 0)
        #expect(throws: AviaryError.self) { _ = try read(root) }
        // The link is left as it was: nothing set aside.
        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: root.stateFile)) == outside)

        try FileManager.default.removeItem(atPath: root.base + "/data/projects")
        let elsewhere = root.base + "/elsewhere"
        try FileManager.default.createDirectory(
            atPath: elsewhere + "/web-abc123/agent-state/claude-code",
            withIntermediateDirectories: true)
        try raw([(".claude/projects/p/memory/a.md", Data("secret".utf8))]).write(
            to: URL(fileURLWithPath: elsewhere + "/web-abc123/agent-state/claude-code/state.bin"))
        #expect(symlink(elsewhere, root.base + "/data/projects") == 0)
        #expect(throws: AviaryError.self) { _ = try read(root) }
    }

    @Test func theMemoryPathsComeFromTheContextFiles() {
        let paths = AgentStateMemoryReader.memoryPaths([
            ("user-memory", true, ".claude/CLAUDE.md"),
            ("project-memory", false, "CLAUDE.md"),
            ("auto-memory", true, ".claude/projects"),
            ("user-settings", true, ".claude/settings.json"),
        ])
        #expect(paths == [".claude/CLAUDE.md", ".claude/projects"])
        #expect(!AgentStateMemoryReader.isMemory(".claude/projectsX/a.md", memoryPaths: paths))
        #expect(!AgentStateMemoryReader.isMemory(".claude/projects/a.jsonl", memoryPaths: paths))
        #expect(AgentStateMemoryReader.isMemory(".claude/CLAUDE.md", memoryPaths: paths))
    }
}
