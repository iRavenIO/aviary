import AviaryKit
import Darwin
import Dispatch
import Foundation
import Synchronization

// av-registry, the pull-through container image cache on the Mac (stage K, tasks K2 and K3). One
// helper serves every run; each run's gateway forwards `registry.aviary.internal` to its port,
// and only while the run's policy allows the registry (gateway/internal/policy).
//
// The helper starts like the gateway helpers: from `Contents/Helpers`, under `sandbox-exec` with
// `Contents/Resources/sandbox/registry.sb`, through a `HelperSupervisor`. It listens on
// `127.0.0.1:0`, so the kernel picks a free loopback port with no race between a probe and the
// bind, and it prints "listening <addr>" on standard output once it accepts requests; the port is
// read from that line. Restart policy as the gateway helpers: none. When the helper ends, the
// cache is off (port 0) for the runs that start after.

/// The running av-registry of this daemon.
public final class RegistryHelper: Sendable {
    /// The binary's name in the helpers folder.
    public static let helperName = "av-registry"
    /// The sandbox profile's file name in the sandbox folder.
    public static let profileName = "registry.sb"
    /// The listen address: a literal loopback IP and port 0, so the kernel picks the port.
    public static let listenAddress = "127.0.0.1:0"
    /// How long the start waits for the "listening" line. Spec is silent: 10 seconds, the same
    /// as the CA certificate of a run gateway.
    public static let listenTimeout: Duration = .seconds(10)
    /// The longest "listening" line read. Anything longer is not the helper's line.
    static let maxLineBytes = 256

    /// The real paths the helper starts from.
    public struct Paths: Sendable, Equatable {
        public var helper: String
        public var helperFolder: String
        public var profile: String
        public var cacheRoot: String

        public init(helper: String, helperFolder: String, profile: String, cacheRoot: String) {
            self.helper = helper
            self.helperFolder = helperFolder
            self.profile = profile
            self.cacheRoot = cacheRoot
        }
    }

    /// The loopback port the helper listens on.
    public let port: Int
    private let process: HelperProcess
    private let supervisor: HelperSupervisor

    private init(port: Int, process: HelperProcess, supervisor: HelperSupervisor) {
        self.port = port
        self.process = process
        self.supervisor = supervisor
    }

    /// The real paths of the helper, its profile and the cache folder. Nil when the binary or
    /// the profile is missing: the cache is then off and runs get registry port 0. Makes the
    /// cache folder (mode 0700) when it does not exist.
    public static func paths(
        helpersFolder: URL, sandboxFolder: URL, cacheRoot: URL
    ) -> Paths? {
        let helper = helpersFolder.appendingPathComponent(helperName).path
        guard let realHelper = real(helper),
            FileManager.default.isExecutableFile(atPath: realHelper),
            let realProfile = real(sandboxFolder.appendingPathComponent(profileName).path)
        else { return nil }
        do {
            try FileManager.default.createDirectory(
                at: cacheRoot, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        guard let realRoot = real(cacheRoot.path) else { return nil }
        return Paths(
            helper: realHelper, helperFolder: (realHelper as NSString).deletingLastPathComponent,
            profile: realProfile, cacheRoot: realRoot)
    }

    /// The arguments after the program name.
    public static func arguments(_ paths: Paths) -> [String] {
        ["-root", paths.cacheRoot, "-listen", listenAddress]
    }

    /// The helper's start, with its standard output handed at 1.
    public static func spec(_ paths: Paths, stdout: HandedDescriptor) -> HelperSpec {
        HelperSpec(
            name: helperName, executable: paths.helper, arguments: arguments(paths),
            environment: [:], descriptors: [stdout], sandboxProfile: paths.profile,
            sandboxParameters: [
                "HELPER": paths.helper, "HELPER_DIR": paths.helperFolder,
                "CACHE_ROOT": paths.cacheRoot,
            ])
    }

    /// The port of a "listening 127.0.0.1:<port>" line, or nil. Only a loopback IP and a port
    /// of 1024 to 65535 are taken, as the gateway's `registryPort` check.
    public static func port(ofListeningLine line: String) -> Int? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "listening" else { return nil }
        let address = parts[1]
        guard let colon = address.lastIndex(of: ":") else { return nil }
        let host = address[address.startIndex..<colon]
        guard host == "127.0.0.1" || host == "[::1]" else { return nil }
        let digits = address[address.index(after: colon)...]
        guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
            let port = Int(digits), (GatewayWire.minLoopbackPort...65535).contains(port)
        else { return nil }
        return port
    }

    /// Starts av-registry. Nil when it is not installed, or when it did not report its port in
    /// time; the cache is then off. `onExit` runs once when a started helper ends.
    public static func start(
        helpersFolder: URL, sandboxFolder: URL, cacheRoot: URL,
        supervisor: HelperSupervisor,
        log: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (HelperExit) -> Void = { _ in },
        timeout: Duration = listenTimeout
    ) async -> RegistryHelper? {
        guard
            let paths = paths(
                helpersFolder: helpersFolder, sandboxFolder: sandboxFolder, cacheRoot: cacheRoot)
        else {
            log("\(helperName) is not installed; the container image cache is off.")
            return nil
        }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else {
            log("\(helperName) could not get its output pipe; the container image cache is off.")
            return nil
        }
        let readEnd = ends[0]
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        let process: HelperProcess
        do {
            process = try await supervisor.start(
                spec(paths, stdout: .owned(ends[1], as: 1))
            ) { _, exit in
                log("\(helperName) ended (\(exit)); the container image cache is off.")
                onExit(exit)
            }
        } catch {
            close(ends[0])
            close(ends[1])
            log("\(helperName) did not start: \(error.message)")
            return nil
        }
        let line = await firstLine(readEnd, timeout: timeout)
        guard let line, let port = port(ofListeningLine: line) else {
            close(readEnd)
            await supervisor.stop(process)
            log("\(helperName) did not report its port; the container image cache is off.")
            return nil
        }
        // The read end stays open and is drained until the helper ends: a Go program that
        // writes to a closed standard output dies of SIGPIPE.
        drain(readEnd)
        log("\(helperName) started as process \(process.pid) on 127.0.0.1:\(port).")
        return RegistryHelper(port: port, process: process, supervisor: supervisor)
    }

    /// True while the helper runs.
    public var isRunning: Bool { process.exit == nil }

    /// Stops the helper: SIGTERM, then SIGKILL after the supervisor's grace.
    public func stop() async {
        await supervisor.stop(process)
    }

    // MARK: Reading the port

    /// Reads up to the first line break, waiting at most `timeout`. Nil on a timeout, an end of
    /// file before the line break, or a line over `maxLineBytes`.
    static func firstLine(_ fd: Int32, timeout: Duration) async -> String? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout.nanoseconds)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: readLine(fd, deadline: deadline))
            }
        }
    }

    private static func readLine(_ fd: Int32, deadline: UInt64) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count <= maxLineBytes {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return nil }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(min((deadline - now) / 1_000_000 + 1, 1000))
            let ready = poll(&poller, 1, wait)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { return nil }
            if ready == 0 { continue }
            let count = read(fd, &byte, 1)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count == 1 else { return nil }
            if byte == UInt8(ascii: "\n") {
                if bytes.last == UInt8(ascii: "\r") { bytes.removeLast() }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
        }
        return nil
    }

    /// Reads and drops the rest of the helper's standard output until it ends, then closes it.
    private static func drain(_ fd: Int32) {
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 { continue }
                if count < 0 && errno == EINTR { continue }
                break
            }
            close(fd)
        }
        thread.name = "com.iraven.aviary.registry-stdout"
        thread.start()
    }

    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

extension Duration {
    /// The duration in whole nanoseconds, 0 when negative.
    fileprivate var nanoseconds: Int64 {
        let (seconds, attoseconds) = components
        guard seconds >= 0 else { return 0 }
        guard seconds < 9_000_000_000 else { return Int64.max }
        return seconds * 1_000_000_000 + attoseconds / 1_000_000_000
    }
}
