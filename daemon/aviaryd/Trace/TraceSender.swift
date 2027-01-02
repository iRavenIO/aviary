import AviaryKit
import Foundation

/// Where one run stands on its way to the server.
public struct TraceMark: Sendable, Equatable {
    public var run: RunID
    /// What the person had chosen when the run was made. A later choice can only make it less.
    public var level: TraceLevel
    /// The server that was named to the person for this run. No other server gets it.
    public var address: String
    /// Every event up to this number was sent, or left out.
    public var sent: Int
    /// Events that were never sent: too many waited, or the server did not take them.
    public var dropped: Int
    /// The whole run is there.
    public var finished: Bool

    public init(
        run: RunID, level: TraceLevel, address: String, sent: Int = 0, dropped: Int = 0,
        finished: Bool = false
    ) {
        self.run = run
        self.level = level
        self.address = address
        self.sent = sent
        self.dropped = dropped
        self.finished = finished
    }
}

/// A run as the store knows it now.
public struct TraceSource: Sendable {
    public var run: TraceRun
    public var started: EpochMicroseconds
    /// Nil while it runs.
    public var ended: EpochMicroseconds?
    public var failed: Bool
    public var lastEvent: Int

    public init(
        run: TraceRun, started: EpochMicroseconds, ended: EpochMicroseconds?, failed: Bool,
        lastEvent: Int
    ) {
        self.run = run
        self.started = started
        self.ended = ended
        self.failed = failed
        self.lastEvent = lastEvent
    }
}

/// The local log, which is also the queue: nothing is copied to wait.
public protocol TraceStore: Sendable {
    /// The marks that are not finished, the oldest run first.
    func open() async throws -> [TraceMark]
    /// Nil when the run was deleted.
    func source(_ run: RunID) async throws -> TraceSource?
    /// Events above `after`, of the kinds that become a span, ascending.
    func events(_ run: RunID, after: Int, limit: Int) async throws -> [Event]
    /// The call of a tool, for a result that came later.
    func call(_ run: RunID, tool: String, before: Int) async throws -> Event?
    func save(_ mark: TraceMark) async throws
}

/// What is in force now.
public struct TraceSetting: Sendable, Equatable {
    public var level: TraceLevel
    public var address: String

    public init(level: TraceLevel, address: String) {
        self.level = level
        self.address = address
    }

    /// The address without a path, when a key may go there: `https`, with no name and no question in it.
    public static func server(_ address: String) -> URL? {
        guard let all = URLComponents(string: address), all.scheme == "https",
            let host = all.host, !host.isEmpty, all.user == nil, all.password == nil,
            all.query == nil, all.fragment == nil, all.path.isEmpty || all.path == "/"
        else { return nil }
        var out = URLComponents()
        out.scheme = "https"
        out.host = host
        out.port = all.port
        return out.url
    }
}

public struct TraceAnswer: Sendable {
    public var status: Int
    public var body: Data
    /// Seconds that the server asks to wait.
    public var wait: Int?

    public init(status: Int, body: Data = Data(), wait: Int? = nil) {
        self.status = status
        self.body = body
        self.wait = wait
    }
}

/// How the sending stands, in words that the app and the command can show.
public enum TraceState: Sendable, Equatable {
    case off
    case upToDate
    /// The server could not be reached, or asked for time.
    case waiting(seconds: Int)
    case noKey
    case badAddress
    /// The key has no right to send traces.
    case refused
    /// The server has no trace store.
    case noStore
}

/// Sends the trace of runs to one server, in order, and never twice by its own doing.
///
/// A mark moves only after the server took the spans. An answer that was lost leads to the same spans with the same
/// ids, which the store keeps once.
public actor TraceSender {
    public typealias Call = @Sendable (URLRequest) async throws -> TraceAnswer

    /// Above this many waiting events, all runs together, the oldest are left out.
    public static let mostWaiting = 200_000
    static let part = 400
    static let mostBytes = 3 << 20

    private let store: any TraceStore
    private let setting: @Sendable () async -> TraceSetting
    private let key: @Sendable () async -> String?
    private let call: Call
    private let mostWaiting: Int
    private var pauses = 0
    private var known: (address: String, until: ContinuousClock.Instant)?

    public init(
        store: any TraceStore, mostWaiting: Int = TraceSender.mostWaiting,
        setting: @escaping @Sendable () async -> TraceSetting,
        key: @escaping @Sendable () async -> String?, call: @escaping Call
    ) {
        self.store = store
        self.mostWaiting = mostWaiting
        self.setting = setting
        self.key = key
        self.call = call
    }

    private enum Stop: Error {
        case with(TraceState)
        case later(Int?)
    }

    /// Sends what waits, and says how it stands. One pass at a time: the caller runs it again.
    public func pass() async throws -> TraceState {
        let now = await setting()
        guard now.level != .off else { return .off }
        guard let server = TraceSetting.server(now.address) else { return .badAddress }
        let marks = try await limited(store.open().filter { $0.address == now.address })
        guard !marks.isEmpty else { return .upToDate }
        guard let key = await key(), !key.isEmpty else { return .noKey }
        do {
            try await ask(server)
            for mark in marks { try await send(mark, now, server, key) }
            pauses = 0
            return .upToDate
        } catch Stop.with(let state) {
            return state
        } catch Stop.later(let seconds) {
            pauses = min(pauses + 1, 8)
            return .waiting(seconds: min(max(seconds ?? 0, 5 << pauses), 3600))
        }
    }

    /// Leaves out the oldest events when too many wait. The local log keeps them.
    private func limited(_ marks: [TraceMark]) async throws -> [TraceMark] {
        var waits: [Int] = []
        for mark in marks {
            waits.append(max(0, (try await store.source(mark.run)?.lastEvent ?? 0) - mark.sent))
        }
        var over = waits.reduce(0, +) - mostWaiting
        var out = marks
        for at in out.indices where over > 0 && waits[at] > 0 {
            let gone = min(over, waits[at])
            out[at].sent += gone
            out[at].dropped += gone
            over -= gone
            try await store.save(out[at])
        }
        return out
    }

    /// Only a server that says it has Saga gets something.
    private func ask(_ server: URL) async throws {
        if let known, known.address == server.absoluteString, known.until > .now { return }
        let request = URLRequest(
            url: server.appending(path: "odin/v1/products"), timeoutInterval: 30)
        let answer = try await reach(request)
        guard answer.status == 200 else {
            throw answer.status == 404 ? Stop.with(.noStore) : Stop.later(answer.wait)
        }
        struct Product: Decodable { var enabled: Bool? }
        guard let parts = try? JSONDecoder().decode([String: Product].self, from: answer.body)
        else {
            throw Stop.later(nil)
        }
        guard parts["saga"]?.enabled == true else { throw Stop.with(.noStore) }
        known = (server.absoluteString, .now + .seconds(300))
    }

    private func send(
        _ start: TraceMark, _ now: TraceSetting, _ server: URL, _ key: String
    ) async throws {
        var mark = start
        guard let source = try await store.source(mark.run) else {
            mark.finished = true
            return try await store.save(mark)
        }
        let level: TraceLevel = mark.level == .content && now.level == .content ? .content : .facts
        let maker = TraceSpans(run: source.run, level: level)
        var calls: [String: Event] = [:]
        while true {
            // A person who switches it off is heard between two requests.
            guard await setting() == now else { return }
            let events = try await store.events(mark.run, after: mark.sent, limit: Self.part)
            guard let last = events.last else { break }
            for event in events {
                guard let tool = event.toolUseId, calls[tool] == nil else { continue }
                calls[tool] = try await store.call(mark.run, tool: tool, before: event.id)
            }
            let spans = maker.spans(events, calls: &calls)
            mark.dropped += try await post(spans, source.run, server, key)
            mark.sent = last.id
            try await store.save(mark)
        }
        guard let ended = source.ended else { return }
        mark.dropped += try await post(
            [maker.whole(from: source.started, to: ended, failed: source.failed)], source.run,
            server, key)
        mark.finished = true
        try await store.save(mark)
    }

    /// Gives how many spans the server did not take. Those are not sent again.
    private func post(_ spans: [Span], _ run: TraceRun, _ server: URL, _ key: String) async throws
        -> Int
    {
        guard !spans.isEmpty else { return 0 }
        let body = try JSONEncoder().encode(SpanBatch(run: run, spans: spans))
        if body.count > Self.mostBytes, spans.count > 1 {
            return try await halves(spans, run, server, key)
        }
        var request = URLRequest(
            url: server.appending(path: "saga/v1/otlp/v1/traces"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let answer = try await reach(request)
        switch answer.status {
        case 200..<300:
            return min(Self.rejected(answer.body), spans.count)
        case 401, 403: throw Stop.with(.refused)
        case 400, 413, 422:
            return spans.count == 1 ? 1 : try await halves(spans, run, server, key)
        case 404:
            known = nil
            throw Stop.with(.noStore)
        default: throw Stop.later(answer.wait)
        }
    }

    private func halves(_ spans: [Span], _ run: TraceRun, _ server: URL, _ key: String) async throws
        -> Int
    {
        let middle = spans.count / 2
        let first = try await post(Array(spans[..<middle]), run, server, key)
        return first + (try await post(Array(spans[middle...]), run, server, key))
    }

    private func reach(_ request: URLRequest) async throws -> TraceAnswer {
        do { return try await call(request) } catch { throw Stop.later(nil) }
    }

    /// `partialSuccess.rejectedSpans` of OTLP, a number written as text or as a number.
    private static func rejected(_ body: Data) -> Int {
        let all = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let part = all?["partialSuccess"] as? [String: Any]
        if let text = part?["rejectedSpans"] as? String { return max(0, Int(text) ?? 0) }
        return max(0, part?["rejectedSpans"] as? Int ?? 0)
    }
}
