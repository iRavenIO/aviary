import AviaryConfig
import AviaryKit
import AviaryRuns
import Foundation
import Testing

@testable import aviaryd

/// The real files of a temporary folder, with `managed.yaml` and its folder answered as root's:
/// no test can make a file that is.
struct RootsFiles: ConfigFileSystem {
    let managed: String
    private let local = LocalConfigFileSystem()

    static func write(_ address: String, in folder: String) throws -> RootsFiles {
        let managed = folder + "/managed.yaml"
        try Data(
            ("schema: 1\nkind: Managed\nserver:\n  address: \(address)\n"
                + "  signInRequired: true\n").utf8
        ).write(to: URL(fileURLWithPath: managed))
        return RootsFiles(managed: managed)
    }

    private func isRoots(_ path: String) -> Bool {
        path == managed || path == (managed as NSString).deletingLastPathComponent
    }

    private func roots(_ owned: FileOwnership?) -> FileOwnership? {
        owned.map {
            FileOwnership(
                ownerID: 0, permissions: $0.kind == .directory ? 0o755 : 0o644, kind: $0.kind,
                identity: $0.identity)
        }
    }

    func itemKind(atPath path: String) -> FileItemKind { local.itemKind(atPath: path) }
    func readFile(atPath path: String) -> ConfigFileRead { local.readFile(atPath: path) }
    func directoryEntries(atPath path: String) -> [String]? { local.directoryEntries(atPath: path) }
    func linkKind(atPath path: String) -> StoreItemKind { local.linkKind(atPath: path) }
    func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
        local.readFileWithoutFollowingLinks(atPath: path)
    }
    func namesIgnoreCase(atPath path: String) -> Bool { local.namesIgnoreCase(atPath: path) }
    func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        try local.createDirectory(atPath: path, permissions: permissions)
    }
    func permissions(atPath path: String) -> Int? { local.permissions(atPath: path) }
    func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {
        try local.setPermissions(permissions, atPath: path)
    }
    func ownership(atPath path: String) -> FileOwnership? {
        let owned = local.ownership(atPath: path)
        return isRoots(path) ? roots(owned) : owned
    }
    func accessList(atPath path: String) -> AccessListState {
        isRoots(path) ? .noWriteGrant : local.accessList(atPath: path)
    }
    func readFileWithOwnership(atPath path: String) -> OwnedFileRead {
        let read = local.readFileWithOwnership(atPath: path)
        return isRoots(path) ? OwnedFileRead(read: read.read, owner: roots(read.owner)) : read
    }
}

/// ADR 0015: the administrator asks for a sign-in; the daemon's paths that start refuse.
@Suite struct SignInRequiredTests {
    static let company = "https://corp.example"

    @Test func aNewRunAndAResumedRunAreRefusedUntilSignedIn() async throws {
        let folder = NSTemporaryDirectory() + "sign-in-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let home = folder + "/home"
        let project = folder + "/project"
        for path in [home + "/.aviary", project] {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        let files = try RootsFiles.write(Self.company, in: folder)
        let store = ServerPolicyStore(folder: folder + "/server-policy", marks: ServerMarks())
        let loader = ConfigLoader(
            homeDirectory: home, fileSystem: files, physicalMemory: 16 << 30, clock: { Date() },
            serverPolicy: store, managedPath: files.managed)
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(loader: loader),
            memoryLimit: 16 << 30)
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: project, workingFolder: project,
            environment: [:], arguments: [])
        func refusals() async -> [String] {
            var found: [String] = []
            do throws(AviaryError) {
                _ = try await resolver.resolve(request, projectFolder: project)
            } catch {
                found.append(error.message)
            }
            // A run that is resumed is resolved with what it kept.
            do throws(AviaryError) {
                _ = try await resolver.resolve(request, projectFolder: project, pins: [])
            } catch {
                found.append(error.message)
            }
            return found
        }
        let before = await refusals()
        #expect(before.count == 2)
        #expect(before.allSatisfy { $0.contains("asks you to sign in to " + Self.company) })
        _ = try store.take(address: Self.company, bytes: nil, fetchedAt: 1)
        let after = await refusals()
        // The gate is passed: whatever else stops this run, no sign-in is asked for.
        #expect(!after.contains { $0.contains("sign in") })
    }

    @Test(arguments: [false, true])
    func anImageBuildIsRefusedUntilSignedIn(base: Bool) async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let folder = box.serverPolicy.folder + "-managed"
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let files = try RootsFiles.write(Self.company, in: folder)
        let services = FakeServices()
        var environment = box.environment
        environment.managedPath = files.managed
        environment.configFiles = files
        let arguments = base ? ["base", "build"] + box.options : box.imageBuild
        let runner = ForegroundRunner(
            environment: environment,
            makeServices: { _ in
                services.made()
                return services
            }, allowsDebugOptions: true)
        let status = await runner.run(arguments)
        #expect(status != DaemonExit.success)
        #expect(services.makeCount.withLock { $0 } == 0)
        #expect(box.capture.errorText.contains("asks you to sign in"))
    }
}
