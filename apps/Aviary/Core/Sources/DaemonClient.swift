import AviaryKit
import Foundation

/// The four daemon calls the app makes (plan M6 task 4). Tests use a fake.
public protocol DaemonClient: Sendable {
    /// Asks the daemon for its versions.
    func hello() async throws -> DaemonInfo
    /// Lists runs, newest first as the daemon returns them.
    func listRuns() async throws -> [RunSummary]
    /// Lists the base image and the project images.
    func listImages() async throws -> [ImageSummary]
    /// Stops one run and returns its new summary.
    func stopRun(_ runId: String) async throws -> RunSummary
}

/// The live client over `DaemonConnection`. It keeps one connection, drops it after any failure,
/// and gives each call 2 seconds. A call on a kept connection that fails for another reason than
/// the time limit is tried once more on a new connection, because the daemon may have been
/// restarted since the last call.
public final class LiveDaemonClient: DaemonClient, @unchecked Sendable {
    private let serviceName: String
    private let teamIdentifier: String
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var connection: DaemonConnection?

    /// Makes a client.
    /// - Parameters:
    ///   - serviceName: the Mach service, `ServiceName.debug(root:)` of the configuration root.
    ///   - teamIdentifier: used only by a Release build to build the peer requirement.
    ///   - timeout: the limit of one call, in seconds.
    public init(serviceName: String, teamIdentifier: String = "", timeout: TimeInterval = 2) {
        self.serviceName = serviceName
        self.teamIdentifier = teamIdentifier
        self.timeout = timeout
    }

    /// Closes the kept connection, if any.
    public func close() {
        let old = lock.withLock { () -> DaemonConnection? in
            defer { connection = nil }
            return connection
        }
        old?.close()
    }

    public func hello() async throws -> DaemonInfo { try await perform { try await $0.hello() } }

    public func listRuns() async throws -> [RunSummary] {
        try await perform { try await $0.listRuns() }
    }

    public func listImages() async throws -> [ImageSummary] {
        try await perform { try await $0.listImages() }
    }

    public func stopRun(_ runId: String) async throws -> RunSummary {
        try await perform { try await $0.stopRun(runId) }
    }

    // MARK: Plumbing

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private func current() throws -> (DaemonConnection, reused: Bool) {
        if let kept = lock.withLock({ connection }) { return (kept, true) }
        let policy = try PeerPolicy.forThisBuild(teamIdentifier: teamIdentifier)
        return lock.withLock {
            if let connection { return (connection, true) }
            let made = DaemonConnection(machServiceName: serviceName, policy: policy)
            connection = made
            return (made, false)
        }
    }

    private func drop(_ failed: DaemonConnection) {
        lock.withLock { if connection === failed { connection = nil } }
        failed.close()
    }

    private func perform<T: Sendable>(
        _ call: @escaping @Sendable (DaemonConnection) async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            attempt += 1
            let (conn, reused) = try current()
            let timedOut = Flag()
            let limit = timeout
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                timedOut.set()
                conn.close()
            }
            do {
                let value = try await call(conn)
                timer.cancel()
                return value
            } catch {
                timer.cancel()
                drop(conn)
                if timedOut.isSet {
                    throw AviaryError(
                        .internal, message: "The Aviary daemon did not answer in time.")
                }
                if reused && attempt == 1 { continue }
                throw error
            }
        }
    }
}
