import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

/// av-registry's start, and its port in the gateway's `start` message. Temporary
/// folders only; the helper is a shell script under a permissive profile.
@Suite struct RegistryHelperTests {
    private static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-k3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func body(_ message: GatewayControl) throws -> String {
        String(decoding: try GatewayWire.frame(message).bytes.dropFirst(4), as: UTF8.self)
    }

    /// A helpers folder with `av-registry` running `script`, and a sandbox folder with a
    /// permissive `registry.sb`.
    private static func install(_ script: String, in root: URL) throws -> (URL, URL) {
        let helpers = root.appendingPathComponent("Helpers", isDirectory: true)
        let sandbox = root.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let helper = helpers.appendingPathComponent("av-registry")
        try ("#!/bin/sh\n" + script).write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        try "(version 1)\n(allow default)\n".write(
            to: sandbox.appendingPathComponent("registry.sb"), atomically: true, encoding: .utf8)
        return (helpers, sandbox)
    }

    @Test func theArgumentsNameTheCacheAndALoopbackListenAddress() throws {
        let paths = RegistryHelper.Paths(
            helper: "/A/Helpers/av-registry", helperFolder: "/A/Helpers",
            profile: "/A/sandbox/registry.sb", cacheRoot: "/D/registry-cache")
        #expect(
            RegistryHelper.arguments(paths)
                == ["-root", "/D/registry-cache", "-listen", "127.0.0.1:0"])
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        let spec = RegistryHelper.spec(paths, stdout: HandedDescriptor(fds[1], as: 1) {})
        let (path, argv) = try HelperSupervisor.commandLine(for: spec)
        #expect(path == HelperSupervisor.sandboxExec)
        #expect(
            argv == [
                HelperSupervisor.sandboxExec, "-D", "CACHE_ROOT=/D/registry-cache", "-D",
                "HELPER=/A/Helpers/av-registry", "-D", "HELPER_DIR=/A/Helpers", "-f",
                "/A/sandbox/registry.sb", "/A/Helpers/av-registry", "-root", "/D/registry-cache",
                "-listen", "127.0.0.1:0",
            ])
        #expect(spec.environment.isEmpty)
        #expect(spec.descriptors.map(\.childNumber) == [1])
    }

    @Test func onlyALoopbackListeningLineGivesAPort() {
        #expect(RegistryHelper.port(ofListeningLine: "listening 127.0.0.1:41234") == 41234)
        #expect(RegistryHelper.port(ofListeningLine: "listening [::1]:5000") == 5000)
        for bad in [
            "listening 0.0.0.0:41234", "listening 127.0.0.1:80", "listening 127.0.0.1:70000",
            "listening 127.0.0.1:", "listening 127.0.0.1:12a4", "listening  127.0.0.1:41234",
            "hello 127.0.0.1:41234", "listening localhost:41234", "",
        ] {
            #expect(RegistryHelper.port(ofListeningLine: bad) == nil, "\(bad)")
        }
    }

    @Test func aMissingHelperLeavesTheCacheOff() async throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = LockedLines()
        let helper = await RegistryHelper.start(
            helpersFolder: root.appendingPathComponent("Helpers"),
            sandboxFolder: root.appendingPathComponent("sandbox"),
            cacheRoot: root.appendingPathComponent("registry-cache"),
            supervisor: HelperSupervisor { _ in }, log: { lines.add($0) })
        #expect(helper == nil)
        #expect(lines.all.contains { $0.contains("not installed") })
        #expect(
            RegistryHelper.paths(
                helpersFolder: root, sandboxFolder: root,
                cacheRoot: root.appendingPathComponent("c")) == nil)
    }

    @Test func theHelperStartsAndReportsItsPort() async throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (helpers, sandbox) = try Self.install(
            "echo \"listening 127.0.0.1:41234\"\nexec /bin/sleep 30\n", in: root)
        let cache = root.appendingPathComponent("data/registry-cache", isDirectory: true)
        let supervisor = HelperSupervisor { _ in }
        let helper = try #require(
            await RegistryHelper.start(
                helpersFolder: helpers, sandboxFolder: sandbox, cacheRoot: cache,
                supervisor: supervisor, log: { _ in }))
        #expect(helper.port == 41234)
        #expect(helper.isRunning)
        var isFolder: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: cache.path, isDirectory: &isFolder))
        #expect(isFolder.boolValue)
        await helper.stop()
        #expect(!helper.isRunning)
    }

    @Test func aHelperThatReportsNoPortIsStopped() async throws {
        let root = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let (helpers, sandbox) = try Self.install(
            "echo \"listening 0.0.0.0:41234\"\nexec /bin/sleep 30\n", in: root)
        let supervisor = HelperSupervisor { _ in }
        let helper = await RegistryHelper.start(
            helpersFolder: helpers, sandboxFolder: sandbox,
            cacheRoot: root.appendingPathComponent("c"), supervisor: supervisor, log: { _ in },
            timeout: .seconds(5))
        #expect(helper == nil)
        #expect(await supervisor.running.isEmpty)
    }

    /// The field `fold` (the Go `wire.Start.Fold`, after
    /// `registryPort`) is sent only for `rules` and `model`; absent means off on the Go side.
    @Test func theStartCarriesTheFoldModeOnlyWhenOn() throws {
        var plan = GatewayPlan(
            runID: "run-1", mode: .allowlist,
            rules: [GatewayRule(id: "hub", host: "registry-1.docker.io", port: 443)],
            macAddress: "02:00:00:00:00:01", helpersFolder: URL(fileURLWithPath: "/h"),
            sandboxFolder: URL(fileURLWithPath: "/s"), rulesFolder: URL(fileURLWithPath: "/r"))
        for off in ["off", "", "bogus"] {
            plan.fold = off
            #expect(!(try Self.body(.start(plan.start))).contains("fold"), "\(off)")
        }
        plan.fold = "rules"
        #expect(try Self.body(.start(plan.start)).hasSuffix(#","fold":"rules"}}"#))
        plan.fold = "model"
        plan.registryPort = 41234
        #expect(
            try Self.body(.start(plan.start)).hasSuffix(
                #","registryPort":41234,"fold":"model"}}"#))
    }

    @Test func theStartCarriesTheRegistryPortOnlyWhenSet() throws {
        var plan = GatewayPlan(
            runID: "run-1", mode: .allowlist,
            rules: [GatewayRule(id: "hub", host: "registry-1.docker.io", port: 443)],
            macAddress: "02:00:00:00:00:01", helpersFolder: URL(fileURLWithPath: "/h"),
            sandboxFolder: URL(fileURLWithPath: "/s"), rulesFolder: URL(fileURLWithPath: "/r"))
        #expect(plan.start.registryPort == 0)
        #expect(!(try Self.body(.start(plan.start))).contains("registryPort"))
        plan.registryPort = 41234
        #expect(plan.start.registryPort == 41234)
        #expect(try Self.body(.start(plan.start)).hasSuffix(#","registryPort":41234}}"#))
        // Every mode carries it, as the Go `wire.Start`.
        plan.mode = .blocked
        #expect(try Self.body(.start(plan.start)).contains(#""registryPort":41234"#))
    }

    @Test func aRegistryPortBelow1024OrAbove65535IsRefused() {
        for port in [-1, 80, 1023, 65536] {
            #expect(throws: GatewayWireError.self) {
                _ = try GatewayWire.frame(
                    .start(GatewayStart(mode: .allowlist, registryPort: port)))
            }
        }
    }
}

private final class LockedLines: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}
