import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Negative tests for policy reading: each one fails
/// without its fix.
@Suite struct PolicyReviewFixTests {
    typealias S = PolicySourceTests
    typealias P = PolicyFoldTests
    typealias T = PrecedenceFoldTests

    static let globalPath = S.root + "/config.yaml"

    /// A fake with only a root-owned system policy of `text` and the person's root folder.
    static func system(_ text: String) -> S.FakeFileSystem {
        let fs = S.both()
        fs.items[S.personPath] = nil
        fs.items[S.systemPath]?.data = Data(text.utf8)
        return fs
    }

    static func policyText(_ body: String) -> String {
        "schema: 1\nkind: Policy\nid: acme-admin\nversion: 4\n" + body
    }

    // MARK: a refused value gives way

    @Test func aValueOutsideARangeGivesWayToTheAllowedBound() throws {
        let fs = Self.system(Self.policyText("allow:\n  run.vm.cpus: {max: 2}\n"))
        fs.items[Self.globalPath] = .init(
            kind: .file, owner: 501,
            data: Data("schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: 4\n".utf8))
        let resolved = try PolicyResolveTests.resolve(fs)
        #expect(resolved.config.tree["run"]?["vm"]?["cpus"]?.int == 2)
        #expect(resolved.output.warnings.contains { $0.problem.contains("does not allow") })
    }

    @Test func aBuiltInValueOutsideTheSetGivesWayToThePolicyDefault() throws {
        let fs = Self.system(
            Self.policyText(
                "defaults:\n  run:\n    network:\n      mode: blocked\n"
                    + "allow:\n  run.network.mode: [blocked]\n"))
        let resolved = try PolicyResolveTests.resolve(fs)
        #expect(resolved.config.tree["run"]?["network"]?["mode"]?.string == "blocked")
    }

    // MARK: a forced profile locks its dimension keys in the gate

    @Test func aForcedProfileRefusesAnotherNetworkModeLive() throws {
        let policy = try P.policy(force: #"{"run": {"profile": "strict"}}"#)
        PolicyGateTests.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(PolicyGate.networkModePath, to: .string("open"), under: policy)
        }
        try PolicyGate.checkSet(
            PolicyGate.networkModePath, to: .string("allowlist"), under: policy)
    }

    // MARK: no agents.<id>.run in a policy

    @Test(arguments: [
        #"{"force": {"agents": {"claude-code": {"run": {"network": {"mode": "blocked"}}}}}}"#,
        #"{"allow": {"agents.claude-code.run.vm.cpus": {"max": 2}}}"#,
    ])
    func aPolicyMayNotNameAnAgentsRunSection(_ section: String) throws {
        let body = String(section.dropFirst().dropLast())
        let text = #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "# + body + "}"
        let parsed = PolicyDocument.parse(
            try NodeBuilder.json(text, file: P.policyFile), file: P.policyFile)
        #expect(parsed.diagnostics.contains { $0.problem.contains("agent's run section") })
    }

    // MARK: a linked root without a policy file

    @Test func aLinkedRootWithoutAPolicyFileHoldsNoPolicy() {
        let fs = S.FakeFileSystem()
        fs.items[S.root] = .init(kind: .symbolicLink, owner: 501)
        let state = S.load(fs)
        #expect(!state.stopsRuns)
        #expect(state.document == nil)
    }

    // MARK: the write target check is not only lexical

    @Test(arguments: [
        S.root + "/Policy.yaml", S.root + "/POLICY.YAML", S.root + "/./sub/../policy.yaml",
        "/elsewhere/policy.yaml",
    ])
    func aPolicyFileIsRefusedWhateverItsCaseOrFolder(_ target: String) {
        do {
            try PolicyGate.checkWriteTarget(target, policyPaths: [S.systemPath, S.personPath])
            Issue.record("\(target) was not refused")
        } catch {
            #expect(error.code == .invalidState)
        }
    }

    @Test func aPathThroughALinkedFolderIsRefused() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("p1fix-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.createDirectory(
            atPath: base + "/real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: base + "/link", withDestinationPath: base + "/real")
        do {
            try PolicyGate.checkWriteTarget(
                base + "/link/config.yaml", policyPaths: [base + "/real/config.yaml"])
            Issue.record("a path through a link was not refused")
        } catch {
            #expect(error.code == .invalidState)
        }
        try PolicyGate.checkWriteTarget(
            base + "/real/config.yaml", policyPaths: [base + "/real/policy.yaml"])
    }

    // MARK: an agent's run section is gated at run.*

    @Test func anAgentsRunSectionIsCheckedAtRun() throws {
        let policy = try P.policy(force: #"{"run": {"network": {"mode": "allowlist"}}}"#)
        let file = try PolicyGateTests.node(
            #"{"agents": {"claude-code": {"run": {"network": {"mode": "open"}}}}}"#)
        PolicyGateTests.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkFile(file, under: policy)
        }
        let fine = try PolicyGateTests.node(
            #"{"agents": {"claude-code": {"run": {"network": {"mode": "allowlist"}}}}}"#)
        try PolicyGate.checkFile(fine, under: policy)
    }

    // MARK: access lists and the opened file

    /// What cannot be told stops runs.
    @Test(arguments: [
        "file access list", "file swapped", "folder access list", "folder ownership",
    ])
    func aSystemFileThatCannotBeToldStopsRuns(_ fault: String) {
        let fs = S.both()
        switch fault {
        case "file access list": fs.items[S.systemPath]?.acl = .unknown
        case "folder access list": fs.items[S.systemFolder]?.acl = .unknown
        case "folder ownership": fs.items[S.systemFolder]?.examinable = false
        default:
            fs.items[S.systemPath]?.opened = FileOwnership(
                ownerID: 0, permissions: 0o644, kind: .file,
                identity: FileIdentity(device: 1, inode: 99))
        }
        #expect(S.load(fs).stopsRuns, "\(fault)")
    }

    @Test(arguments: [
        "folder grants write", "file grants write",
        "opened file not root", "opened file group-writable",
    ])
    func aSystemFileFailingTheDeeperCheckIsNotThePolicy(_ fault: String) throws {
        let fs = S.both()
        let swappedOwner = FileOwnership(
            ownerID: 501, permissions: 0o644, kind: .file,
            identity: FileIdentity(device: 1, inode: 7))
        switch fault {
        case "folder grants write": fs.items[S.systemFolder]?.acl = .grantsWrite
        case "file grants write": fs.items[S.systemPath]?.acl = .grantsWrite
        case "opened file not root": fs.items[S.systemPath]?.opened = swappedOwner
        default:
            fs.items[S.systemPath]?.opened = FileOwnership(
                ownerID: 0, permissions: 0o664, kind: .file,
                identity: FileIdentity(device: 1, inode: 7))
        }
        let active = try S.active(S.load(fs))
        #expect(active.source == .person, "\(fault)")
        #expect(active.notices.map(\.filePath) == [S.systemPath])
        // The control: the same fake without the fault gives the administrator's policy.
        #expect(try S.active(S.load(S.both())).source == .system)
    }

    @Test func theLocalFileSystemReadsAccessListsAndTheOpenedFile() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("p1fix-acl-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let file = base + "/policy.yaml"
        try "x".write(toFile: file, atomically: false, encoding: .utf8)
        let local = LocalConfigFileSystem()
        #expect(local.accessList(atPath: file) == .noWriteGrant)
        #expect(local.accessList(atPath: base + "/missing") == .unknown)
        let owned = local.readFileWithOwnership(atPath: file)
        #expect(owned.read == .contents(Data("x".utf8)))
        #expect(owned.owner?.ownerID == getuid())
        #expect(owned.owner?.identity != nil)
        #expect(owned.owner?.identity == local.ownership(atPath: file)?.identity)

        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow write", file]
        try chmod.run()
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)
        #expect(local.accessList(atPath: file) == .grantsWrite)

        // The store's file system reports the same, not the protocol's empty defaults.
        let store = LocalConfigStoreFileSystem()
        #expect(store.ownership(atPath: file) == local.ownership(atPath: file))
        #expect(store.accessList(atPath: file) == .grantsWrite)
        #expect(store.readFileWithOwnership(atPath: file).owner?.ownerID == getuid())
    }

    // MARK: a `*` rule fills the first allowed value

    @Test func aStarRuleFillsTheFirstAllowedValue() throws {
        let policy = try P.policy(allow: #"{"mcp.servers.*.way": ["off", "copy"]}"#)
        let levels = [
            try T.level(.project, #"{"mcp": {"servers": {"github": {"way": "connect"}}}}"#)
        ]
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(result.tree["mcp"]?["servers"]?["github"]?["way"]?.string == "off")
    }
}
