import AviaryCredentials
import AviaryKit
import AviaryStorage
import AviaryTrace
import Foundation
import Synchronization

/// The event database as the queue of `TraceSender`.
struct StoredTrace: TraceStore {
    let database: AviaryDatabase

    func open() async throws -> [TraceMark] {
        try await database.read { try $0.openTraceMarks() }.compactMap { row in
            TraceLevel(rawValue: row.level).map {
                TraceMark(
                    run: row.run, level: $0, address: row.address, sent: row.sent,
                    dropped: row.dropped, finished: row.finished)
            }
        }
    }

    func source(_ id: RunID) async throws -> TraceSource? {
        let (run, last) = try await database.read { db in
            (try db.run(id: id), try db.newestEvents(run: id, count: 1).last?.id ?? 0)
        }
        guard let run else { return nil }
        let ended = run.state.isEnded ? run.endedAt ?? run.startedAt ?? 0 : nil
        return TraceSource(
            run: TraceRun(
                id: id, agentId: run.agentId, version: ProductVersion.current,
                throughGateway: Self.throughGateway(run.effectiveConfig)),
            started: run.startedAt ?? ended ?? 0, ended: ended,
            failed: run.state == .failed, lastEvent: last)
    }

    /// Whether the run's own stored settings name a model gateway.
    static func throughGateway(_ config: RecordJSON?) -> Bool {
        var node = config
        for key in ["run", "agent", "modelGateway", "address"] {
            guard case .object(let all)? = node else { return false }
            node = all[key]
        }
        if case .string(let address)? = node { return !address.isEmpty }
        return false
    }

    func events(_ run: RunID, after: Int, limit: Int) async throws -> [Event] {
        try await database.read {
            try $0.eventsAfter(run: run, afterId: after, limit: limit, kinds: TraceSpans.kinds)
        }
    }

    func call(_ run: RunID, tool: String, before: Int) async throws -> Event? {
        try await database.read { try $0.toolCall(run: run, toolUseId: tool, before: before) }
    }

    func save(_ mark: TraceMark) async throws {
        let row = TraceMarkRow(
            run: mark.run, level: mark.level.rawValue, address: mark.address, sent: mark.sent,
            dropped: mark.dropped, finished: mark.finished)
        try await database.write { try $0.moveTraceMark(row) }
    }
}

/// The calls to the server. No cookie, no cache, and no other address than the one that was asked.
final class TraceCalls: NSObject, URLSessionTaskDelegate, Sendable {
    /// More than an answer of this kind ever is.
    static let mostBytes = 1 << 20

    private static func session() -> URLSession {
        let setting = URLSessionConfiguration.ephemeral
        setting.httpCookieStorage = nil
        setting.urlCache = nil
        setting.urlCredentialStorage = nil
        setting.timeoutIntervalForResource = 120
        return URLSession(configuration: setting)
    }
    private let session = TraceCalls.session()

    func call(_ request: URLRequest) async throws -> TraceAnswer {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let answer = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            guard body.count <= Self.mostBytes else { throw URLError(.dataLengthExceedsMaximum) }
        }
        return TraceAnswer(
            status: answer.statusCode, body: body,
            wait: answer.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) })
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

/// Runs the sender while the daemon lives. With nothing that waits it reads one small table and no more.
final class LiveTrace: Sendable {
    static let account = "trace"
    static let pause: Duration = .seconds(15)

    private let sender: TraceSender
    private let store: any TraceStore
    private let log: @Sendable (String) -> Void
    private let job = Mutex<Task<Void, Never>?>(nil)
    private let last = Mutex<TraceState?>(nil)

    init(
        store: any TraceStore, sender: TraceSender, log: @escaping @Sendable (String) -> Void
    ) {
        self.store = store
        self.sender = sender
        self.log = log
    }

    static func setting(_ settings: ConfigGlobal?) -> TraceSetting {
        let chosen = settings?.integrations
        return TraceSetting(
            level: chosen?.trace.flatMap { TraceLevel(rawValue: $0.rawValue) } ?? .off,
            address: chosen?.otlpEndpoint ?? "")
    }

    /// The mark of a run that is made now: none when nothing may leave this Mac.
    static func mark(_ run: RunID, _ setting: TraceSetting) -> TraceMarkRow? {
        guard setting.level != .off, TraceSetting.server(setting.address) != nil else { return nil }
        return TraceMarkRow(run: run, level: setting.level.rawValue, address: setting.address)
    }

    /// How the last pass ended; nil before the first.
    var state: TraceState? { last.withLock { $0 } }

    func start() {
        job.withLock { job in
            guard job == nil else { return }
            job = Task { [self] in
                while !Task.isCancelled {
                    let wait = await pass()
                    do { try await Task.sleep(for: wait) } catch { return }
                }
            }
        }
    }

    func stop() async {
        let job = job.withLock { $0 }
        job?.cancel()
        await job?.value
    }

    private func pass() async -> Duration {
        do {
            guard try await !store.open().isEmpty else { return Self.pause }
            let state = try await sender.pass()
            let before = last.withLock { last in
                defer { last = state }
                return last
            }
            if state != before, let line = Self.line(state) { log(line) }
            if case .waiting(let seconds) = state { return .seconds(seconds) }
            return Self.pause
        } catch {
            // The database could not be read. Nothing was marked as sent.
            return .seconds(60)
        }
    }

    /// The line of the daemon's log. It names no server and no run.
    static func line(_ state: TraceState) -> String? {
        switch state {
        case .off: nil
        case .upToDate: "The trace server has everything that it gets."
        case .waiting: "The trace server cannot be reached. The trace waits on this Mac."
        case .noKey: "The trace is not sent: there is no key for the trace server."
        case .badAddress: "The trace is not sent: the trace server needs an https address."
        case .refused: "The trace is not sent: the key has no right to send traces."
        case .noStore: "The trace is not sent: the server has no trace store."
        }
    }
}
