import AviaryKit
import CryptoKit
import Foundation
import Testing

@testable import AviaryConfig

/// The two places of a policy, over a fake file system.
@Suite struct PolicySourceTests {
    static let systemFolder = "/fake/Library/Application Support/Aviary"
    static let systemPath = systemFolder + "/policy.yaml"
    static let root = "/fake/home/.aviary"
    static let personPath = root + "/policy.yaml"

    static let systemText = """
        schema: 1
        kind: Policy
        id: acme-admin
        version: 4
        force:
          run:
            network:
              mode: allowlist
        """
    static let personText = """
        schema: 1
        kind: Policy
        id: my-own
        version: 1
        allow:
          run.vm.cpus: {max: 4}
        """

    /// A file system of items by path, each with an owner, a mode and a kind.
    final class FakeFileSystem: ConfigFileSystem, @unchecked Sendable {
        struct Item {
            var kind: StoreItemKind
            var owner: UInt32 = 0
            var mode = 0o644
            var data = Data()
            var acl = AccessListState.noWriteGrant
            var inode: UInt64 = 7
            /// What the opened descriptor reports, when it differs from the path's item (a
            /// file swapped between the check and the read).
            var opened: FileOwnership?
            /// The swap above happens at one read only.
            var swappedOnce = false
            /// False: `lstat` of it fails, as below a folder nobody else may search.
            var examinable = true
        }
        var items: [String: Item] = [:]
        /// Every path the code asked about, in order.
        var asked: [String] = []

        func itemKind(atPath path: String) -> FileItemKind { .missing }
        func readFile(atPath path: String) -> ConfigFileRead {
            readFileWithoutFollowingLinks(atPath: path)
        }
        func directoryEntries(atPath path: String) -> [String]? { nil }
        func linkKind(atPath path: String) -> StoreItemKind {
            asked.append(path)
            return items[path]?.kind ?? .missing
        }
        func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
            asked.append(path)
            guard let item = items[path] else { return .missing }
            guard item.kind == .file else { return .unreadable(reason: "it is a symbolic link") }
            return .contents(item.data)
        }
        func namesIgnoreCase(atPath path: String) -> Bool { false }
        func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {}
        func permissions(atPath path: String) -> Int? { items[path]?.mode }
        func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {}
        func ownership(atPath path: String) -> FileOwnership? {
            asked.append(path)
            return items[path].flatMap { $0.examinable ? Self.record($0) : nil }
        }
        static func record(_ item: Item) -> FileOwnership {
            FileOwnership(
                ownerID: item.owner, permissions: item.mode, kind: item.kind,
                identity: FileIdentity(device: 1, inode: item.inode))
        }
        func accessList(atPath path: String) -> AccessListState {
            asked.append(path)
            return items[path]?.acl ?? .unknown
        }
        func readFileWithOwnership(atPath path: String) -> OwnedFileRead {
            let read = readFileWithoutFollowingLinks(atPath: path)
            guard let item = items[path] else { return OwnedFileRead(read: read, owner: nil) }
            if item.swappedOnce { items[path]?.opened = nil }
            return OwnedFileRead(read: read, owner: item.opened ?? Self.record(item))
        }
    }

    /// A fake with a valid, root-owned system policy and a valid person's policy.
    static func both() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.items[systemFolder] = .init(kind: .directory, mode: 0o755)
        fs.items[systemPath] = .init(kind: .file, data: Data(systemText.utf8))
        fs.items[root] = .init(kind: .directory, owner: 501, mode: 0o700)
        fs.items[personPath] = .init(kind: .file, owner: 501, data: Data(personText.utf8))
        return fs
    }

    static func load(_ fs: FakeFileSystem) -> PolicyState {
        PolicySource(systemPath: systemPath, personPath: personPath, fileSystem: fs).load()
    }

    static func active(_ state: PolicyState) throws -> ActivePolicy {
        guard case .active(let active) = state else {
            Issue.record("not active: \(state)")
            throw CancellationError()
        }
        return active
    }

    // MARK: Ownership

    @Test func bothValidSystemWinsWithNotice() throws {
        let active = try Self.active(Self.load(Self.both()))
        #expect(active.source == .system && active.path == Self.systemPath)
        #expect(active.document.id == "acme-admin" && active.document.version == 4)
        #expect(active.notices.map(\.filePath) == [Self.personPath])
        #expect(active.notices.allSatisfy { $0.severity == .warning })
    }

    /// Each way the system file can fail the ownership check: it is not the policy, the
    /// person's file applies, and a notice says why.
    @Test(arguments: [
        "file not root", "folder not root", "file group-writable", "file other-writable",
        "folder group-writable", "folder other-writable", "file is a link", "folder is a link",
    ])
    func untrustedSystemFileIsNotThePolicy(_ fault: String) throws {
        let fs = Self.both()
        switch fault {
        case "file not root": fs.items[Self.systemPath]?.owner = 501
        case "folder not root": fs.items[Self.systemFolder]?.owner = 501
        case "file group-writable": fs.items[Self.systemPath]?.mode = 0o664
        case "file other-writable": fs.items[Self.systemPath]?.mode = 0o646
        case "folder group-writable": fs.items[Self.systemFolder]?.mode = 0o775
        case "folder other-writable": fs.items[Self.systemFolder]?.mode = 0o757
        case "file is a link": fs.items[Self.systemPath]?.kind = .symbolicLink
        default: fs.items[Self.systemFolder]?.kind = .symbolicLink
        }
        let active = try Self.active(Self.load(fs))
        #expect(active.source == .person, "\(fault)")
        #expect(active.document.id == "my-own")
        #expect(active.notices.map(\.filePath) == [Self.systemPath])
        #expect(active.notices.first?.problem.contains("ignored") == true)

        // Without a person's file there is no policy, and the notice still says why.
        fs.items[Self.personPath] = nil
        let none = Self.load(fs)
        #expect(none.document == nil && !none.stopsRuns)
        #expect(none.notices.map(\.filePath) == [Self.systemPath])
    }

    @Test func aFileSystemThatCannotTellTheOwnerStopsRuns() {
        // The protocol's default `ownership` reports nothing.
        struct Plain: ConfigFileSystem {
            let inner: FakeFileSystem
            func itemKind(atPath path: String) -> FileItemKind { .missing }
            func readFile(atPath path: String) -> ConfigFileRead { inner.readFile(atPath: path) }
            func directoryEntries(atPath path: String) -> [String]? { nil }
            func linkKind(atPath path: String) -> StoreItemKind { inner.linkKind(atPath: path) }
            func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
                inner.readFileWithoutFollowingLinks(atPath: path)
            }
            func namesIgnoreCase(atPath path: String) -> Bool { false }
            func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {}
            func permissions(atPath path: String) -> Int? { nil }
            func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {}
        }
        let state = PolicySource(
            systemPath: Self.systemPath, personPath: Self.personPath,
            fileSystem: Plain(inner: Self.both())
        ).load()
        #expect(state.stopsRuns)
    }

    // MARK: Invalid and none

    @Test func invalidTrustedSystemFileStopsRuns() {
        let fs = Self.both()
        fs.items[Self.systemPath]?.data = Data(
            (Self.systemText + "\nallow:\n  run.network.mode: [open]\n").utf8)
        let state = Self.load(fs)
        guard case .invalid(let path, let diagnostics, _) = state else {
            Issue.record("not invalid: \(state)")
            return
        }
        #expect(path == Self.systemPath)
        #expect(!diagnostics.isEmpty)
        #expect(state.stopsRuns && state.document == nil)
    }

    @Test func invalidPersonFileStopsRuns() {
        let fs = Self.both()
        fs.items[Self.systemPath] = nil
        fs.items[Self.personPath]?.data = Data("schema: 1\nkind: Policy\nid: Bad Id\n".utf8)
        let state = Self.load(fs)
        #expect(state.stopsRuns)
        fs.items[Self.personPath]?.data = Data("schema: 1\nkind: [\n".utf8)
        #expect(Self.load(fs).stopsRuns)
    }

    @Test func personFileThatIsALinkStopsRuns() {
        let fs = Self.both()
        fs.items[Self.systemPath] = nil
        fs.items[Self.personPath]?.kind = .symbolicLink
        #expect(Self.load(fs).stopsRuns)
        fs.items[Self.personPath]?.kind = .file
        fs.items[Self.root]?.kind = .symbolicLink
        #expect(Self.load(fs).stopsRuns)
    }

    @Test func noFileIsAbsent() {
        let fs = FakeFileSystem()
        #expect(Self.load(fs) == .absent)
    }

    @Test func hashIsOfTheExactBytes() throws {
        let active = try Self.active(Self.load(Self.both()))
        let expected = SHA384.hash(data: Data(Self.systemText.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(active.sha384 == expected && active.sha384.count == 96)
    }

    // MARK: The snapshot

    static func loader(_ fs: FakeFileSystem) -> ConfigLoader {
        ConfigLoader(
            homeDirectory: "/fake/home", root: ConfigRoot(path: root), fileSystem: fs,
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) },
            systemPolicyPath: systemPath)
    }

    @Test func snapshotCarriesThePolicy() throws {
        let snapshot = Self.loader(Self.both()).load()
        #expect(snapshot.policy.document?.id == "acme-admin")
        let none = Self.loader(FakeFileSystem()).load()
        #expect(none.policy == .absent)
        // The policy is no configuration file: it adds no file and no diagnostic.
        #expect(snapshot.files.map(\.path) == none.files.map(\.path))
        #expect(snapshot.diagnostics == none.diagnostics)
    }

    @Test func plainLoaderNeverAsksAboutTheSystemPlace() {
        #expect(ConfigRoot.systemPolicyPath == "/Library/Application Support/Aviary/policy.yaml")
        #expect(ConfigRoot(path: Self.root).policyFilePath == Self.personPath)
        // A valid, root-owned policy sits at the real system path of the fake file system.
        let fs = FakeFileSystem()
        let folder = (ConfigRoot.systemPolicyPath as NSString).deletingLastPathComponent
        fs.items[folder] = .init(kind: .directory, mode: 0o755)
        fs.items[ConfigRoot.systemPolicyPath] = .init(kind: .file, data: Data(Self.systemText.utf8))
        let loader = ConfigLoader(
            homeDirectory: "/fake/home", root: ConfigRoot(path: Self.root), fileSystem: fs,
            physicalMemory: 1, clock: { Date() })
        #expect(loader.systemPolicyPath == nil)
        #expect(loader.load().policy == .absent)
        #expect(!fs.asked.isEmpty)
        #expect(!fs.asked.contains { $0.hasPrefix(folder) }, "\(fs.asked)")
        // A plain source reads no system place either.
        #expect(PolicySource(personPath: Self.personPath, fileSystem: fs).load() == .absent)
        #expect(!fs.asked.contains { $0.hasPrefix(folder) })
        // The constructors of this Mac read it.
        #expect(
            ConfigLoader.forThisMac(root: ConfigRoot(path: Self.root)).systemPolicyPath
                == ConfigRoot.systemPolicyPath)
    }
}
