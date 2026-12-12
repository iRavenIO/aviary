import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import os

/// Writes the records of a run's three gateway helpers to `connections`, `exchanges`,
/// `drop_counters` and `events` (ruling G8). One sink serves every VM of the daemon.
///
/// Records are untrusted data from a sandboxed helper (ruling G15). The wire decoder has
/// already bounded and checked every field; the sink still writes with bound parameters only,
/// never logs a helper's text, and never holds more than a fixed number of records per VM.
///
/// `receive` is called on a helper's reader thread and never waits for the database: it takes
/// one lock, appends to a bounded queue and returns. Writes happen in batches, one transaction
/// per batch, in the order the records arrived, on a short timer or when a batch is full.
///
/// Identity. Each helper numbers its own connections and exchanges, and both tables are keyed
/// by `(runId, id)` with no helper column. Spec is silent: the stored id is the helper's id
/// shifted left by two bits with the helper's code in the low two bits (`storedID`). An
/// exchange's `connectionId` is stored the same way with the sending helper, so it names the
/// connection row of that helper whether the connection record came first or later. Realistic
/// ids stay below 2^53, so JSON readers keep them exact.
///
/// Drop counters. A helper reports the total for each kind since the run started, and the
/// table is keyed by `(runId, kind)` with no helper column. The sink keeps the latest total of
/// each helper and kind, and replaces the row with the sum over the helpers, the earliest
/// `firstTs` and the latest `lastTs`. Rows are replaced, never added to.
///
/// Alerts (ruling G5) become an `events` row (kind `alert`, source `host.gateway`, status
/// `blocked`) and always go to `onAlert`, after the write, whether or not the write succeeded.
/// `caCertificate` records are not the sink's business and are ignored.
///
/// Events and captures (M5 wave 2, rulings E19 to E25). An `event` record from `av-proxy`
/// becomes one row of `events` through `appendEvent`: source `host.gateway`, trust `agent` for
/// what the agent sent (origin `request`) and `host` for what the answer said (origin
/// `response`, E23). A text goes to a blob named `text`. No event is updated after its insert
/// (E20). `capture` chunks are joined in memory (`CaptureJoin`, bounded) and stored as blobs of
/// the `net` or `blocked` event of the exchange whose `captureKey` names them. The sink never
/// reads these bytes. Only `av-proxy` sends either record; from another helper they are refused.
public final class RecordSink: Sendable {
    // Ruling G17: starting values in named constants; the specification gives no numbers.

    /// How long a record may wait before its batch is written.
    public static let flushInterval: Duration = .milliseconds(250)
    /// The most records in one write transaction; a full batch is written at once.
    public static let batchRecords = 256
    /// The most records of one VM waiting or being written. With the wire's limit of 2000
    /// records a second per run, this is one second of records, about 20 MiB at the largest
    /// record size.
    public static let maxQueuedRecordsPerVM = 2048
    /// Alerts have their own small queue, so a flood of other records cannot crowd one out.
    public static let maxQueuedAlertsPerVM = 64
    /// The most (helper, kind) drop totals the sink keeps for one VM.
    public static let maxDropKindsPerVM = 256
    /// A full queue is reported at most once in this interval.
    public static let overflowLogInterval: Duration = .seconds(10)
    /// The most VMs whose unbound records are logged; further VMs are only counted.
    public static let maxUnboundVMsLogged = 64
    /// The most log lines about refused connections and requests of VMs with no run.
    public static let maxUnboundFaultLines = 256

    /// One log line for a connection that did not complete or a request that was blocked; nil
    /// for every other record. It holds the host, the port, the status and the reason, never a
    /// path or a header.
    static let systemLog = AviaryLog.logger("gateway")

    static func faultLine(_ message: GatewayRecordMessage) -> String? {
        func plain(_ text: String) -> String {
            String(
                text.unicodeScalars.prefix(120).map { scalar -> Character in
                    (0x21...0x7e).contains(scalar.value) || scalar == " " ? Character(scalar) : "?"
                })
        }
        switch message {
        case .connection(let c) where c.status != "completed":
            let host = c.name.isEmpty ? c.address : c.name
            return "connection to \(plain(host)):\(c.port) \(plain(c.status)): \(plain(c.reason))"
        case .exchange(let e) where e.decision != "allowed":
            return "request to \(plain(e.host)) \(plain(e.decision)) with \(e.status): "
                + plain(e.reason)
        default:
            return nil
        }
    }

    /// The bounds of one sink. Tests pass small values; the daemon uses `standard`.
    public struct Limits: Sendable {
        public var flushInterval: Duration
        public var batchRecords: Int
        public var maxQueuedRecordsPerVM: Int
        public var maxQueuedAlertsPerVM: Int
        public var maxDropKindsPerVM: Int
        public var overflowLogInterval: Duration

        public static let standard = Limits(
            flushInterval: RecordSink.flushInterval, batchRecords: RecordSink.batchRecords,
            maxQueuedRecordsPerVM: RecordSink.maxQueuedRecordsPerVM,
            maxQueuedAlertsPerVM: RecordSink.maxQueuedAlertsPerVM,
            maxDropKindsPerVM: RecordSink.maxDropKindsPerVM,
            overflowLogInterval: RecordSink.overflowLogInterval)

        public init(
            flushInterval: Duration, batchRecords: Int, maxQueuedRecordsPerVM: Int,
            maxQueuedAlertsPerVM: Int, maxDropKindsPerVM: Int, overflowLogInterval: Duration
        ) {
            self.flushInterval = flushInterval
            self.batchRecords = max(1, batchRecords)
            self.maxQueuedRecordsPerVM = max(1, maxQueuedRecordsPerVM)
            self.maxQueuedAlertsPerVM = max(1, maxQueuedAlertsPerVM)
            self.maxDropKindsPerVM = max(1, maxDropKindsPerVM)
            self.overflowLogInterval = overflowLogInterval
        }
    }

    /// What the sink has counted since it was made.
    public struct Counters: Sendable, Equatable {
        /// Records for a VM with no run bound.
        public var unbound = 0
        /// Records dropped because their VM's queue was full.
        public var overflow = 0
        /// Drop totals not kept because the VM already had `maxDropKindsPerVM` of them.
        public var dropKindOverflow = 0
        /// Rows whose write failed.
        public var failedRows = 0
        /// Rows written.
        public var writtenRows = 0
        /// `event` and `capture` records from a helper other than `av-proxy`.
        public var refused = 0
        /// Captured parts and exchanges dropped for order, size or room.
        public var captureDrops = 0
        /// Blobs that could not be stored; the event is written without them.
        public var blobFailures = 0
    }

    /// The stored id of a helper's connection or exchange id (see the type's comment).
    public static func storedID(_ helper: GatewayHelper, _ id: UInt64) -> Int64 {
        Int64(bitPattern: id << 2) | helperCode(helper)
    }

    /// The helper's code in the low two bits of a stored id.
    public static func helperCode(_ helper: GatewayHelper) -> Int64 {
        switch helper {
        case .netstack: return 1
        case .proxy: return 2
        case .injector: return 3
        }
    }

    fileprivate enum Item: Sendable {
        case connection(GatewayHelper, GatewayConnection)
        case exchange(GatewayHelper, GatewayExchange, CaptureJoin.Taken?)
        case drops([GatewayDropCounter])
        case alert(GatewayHelper, GatewayAlert)
        case event(GatewayHelper, GatewayEvent)

        var isAlert: Bool {
            if case .alert = self { return true }
            return false
        }
    }

    private struct Entry: Sendable {
        let vm: VMID
        let run: RunID
        let item: Item
    }

    private struct DropKey: Hashable {
        let helper: GatewayHelper
        let kind: String
    }

    private struct Queued {
        var records = 0
        var alerts = 0
    }

    private struct State {
        var bindings: [VMID: RunID] = [:]
        var pending: [Entry] = []
        var queued: [VMID: Queued] = [:]
        var dropTotals: [VMID: [DropKey: GatewayDropCounter]] = [:]
        var captures: [VMID: CaptureJoin] = [:]
        /// The hosts of blocked exchanges ("no rule matches") of each VM by connection, kept
        /// until the proxy's record of the connection gives the port and the scheme (stage C).
        var refusedExchanges: [VMID: RefusedExchanges] = [:]
        var unboundLogged: Set<VMID> = []
        var unboundFaultLines = 0
        var overflowSinceLog = 0
        var lastOverflowLog: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
        var tail: Task<Void, Never>?
        var counters = Counters()
    }

    private enum Next {
        case nothing, armTimer, flushNow
    }

    private let database: AviaryDatabase
    private let log: @Sendable (String) -> Void
    private let onAlert: @Sendable (RunID, GatewayAlert) -> Void
    private let limits: Limits
    /// Where captured parts and long texts go. Nil when the data folder cannot be opened, and
    /// then no blob is written. Spec is silent: it is found from the database's own folder, so a
    /// sink can never reach a folder other than its database's.
    private let blobs: BlobRefs?
    private let state = Mutex(State())
    /// Called after the batch that holds the end of a turn is written (M5 wave 5).
    private let turnEnd = Mutex<(@Sendable (RunID, Int?) -> Void)?>(nil)
    /// Called for each record of a VM, before it is stored (E82).
    private let activity = Mutex<(@Sendable (VMID) -> Void)?>(nil)
    /// Called, in the order the records come, when an event of a VM begins or ends a turn (E82).
    private let turnSignal = Mutex<(@Sendable (VMID, TurnSignal) -> Void)?>(nil)
    /// Called for a name or a request of a bound run that the host rules refused (stage C).
    private let refusedHost = Mutex<(@Sendable (RunID, String, Int?, Bool) -> Void)?>(nil)

    /// What an event of the proxy says about the agent's turn (E82).
    public enum TurnSignal: Sendable, Equatable {
        /// A model request of the main thread: the agent is working.
        case began
        /// The model's answer ended the turn (`end_turn`, not a side call).
        case ended
    }

    /// - Parameters:
    ///   - database: the daemon's database.
    ///   - limits: the bounds; tests pass smaller ones.
    ///   - log: one line for the daemon log. It never carries a helper's text.
    ///   - onAlert: each alert of a bound run, so the runs code can add it to the run's notes.
    public init(
        database: AviaryDatabase,
        limits: Limits = .standard,
        log: @escaping @Sendable (String) -> Void,
        onAlert: @escaping @Sendable (RunID, GatewayAlert) -> Void = { _, _ in }
    ) {
        self.database = database
        self.limits = limits
        self.blobs = Self.blobRefs(for: database)
        self.log = log
        self.onAlert = onAlert
    }

    private static func blobRefs(for database: AviaryDatabase) -> BlobRefs? {
        BlobStore.beside(database).map { BlobRefs(database: database, store: $0) }
    }

    /// Sets the function called when a turn of the agent ends: a `context` event of the model's
    /// answer with the stop reason `end_turn` and no `side` mark, read from the proxy's records.
    /// It runs after the batch is written, on the sink's writer task, with the run and the
    /// turn's number when the event names it. It must return quickly.
    public func setTurnEnd(_ handler: @escaping @Sendable (RunID, Int?) -> Void) {
        turnEnd.withLock { $0 = handler }
    }

    /// Sets the function told of each record a helper of a VM sends, the CA certificate aside:
    /// the VM's network is in use, so its run is not idle (E82). Only the VM id is passed, never
    /// the record. It runs on the caller of `receive` and must return at once.
    public func setActivity(_ handler: @escaping @Sendable (VMID) -> Void) {
        activity.withLock { $0 = handler }
    }

    /// Sets the function told, in the order the records come and before they are stored, when an
    /// event of the proxy begins or ends the agent's turn (E82). A request of the main thread
    /// begins it: the proxy sends the request's events once its body has ended, before the
    /// answer. The answer that ends a turn ends it. Only the VM id and the signal are passed,
    /// never the record. It runs on the caller of `receive` and must return at once.
    public func setTurnSignal(_ handler: @escaping @Sendable (VMID, TurnSignal) -> Void) {
        turnSignal.withLock { $0 = handler }
    }

    /// Sets the function told of a name or a request of a bound run that the host rules refused
    /// (next version plan, task C3), so the daemon can ask the person. It gets the run, the host
    /// the gateway saw, the port (nil for a refused name) and whether the request was plain
    /// HTTP. Two records call it:
    /// - a connection record of `av-netstack` with protocol `dns`, status `refused` and the
    ///   reason "name refused by the host rules", with its name; and
    /// - an exchange record of `av-proxy` with decision `blocked` and the reason "no rule
    ///   matches". Its port and scheme are on the proxy's record of the connection, which comes
    ///   when the connection ends, so the call waits for that record.
    /// Only the run and these values are passed, never the record. It runs on the caller of
    /// `receive` and must return at once.
    public func setRefusedHost(
        _ handler: @escaping @Sendable (RunID, _ host: String, _ port: Int?, _ plain: Bool) -> Void
    ) {
        refusedHost.withLock { $0 = handler }
    }

    /// The reason of a name the netstack's DNS refused by the host rules.
    static let refusedNameReason = "name refused by the host rules"
    /// The reason of a request the proxy blocked because no rule matches it.
    static let noRuleReason = "no rule matches"

    /// The hosts of blocked exchanges of one VM, by connection id, bounded.
    struct RefusedExchanges: Sendable {
        /// The most connections kept per VM; the oldest goes first.
        static let maxConnections = 64
        /// The most hosts kept per connection.
        static let maxHostsPerConnection = 4

        private(set) var order: [UInt64] = []
        private(set) var hosts: [UInt64: [String]] = [:]

        mutating func add(connection: UInt64, host: String) {
            if var list = hosts[connection] {
                guard !list.contains(host), list.count < Self.maxHostsPerConnection else { return }
                list.append(host)
                hosts[connection] = list
                return
            }
            if order.count >= Self.maxConnections {
                hosts[order.removeFirst()] = nil
            }
            order.append(connection)
            hosts[connection] = [host]
        }

        mutating func take(connection: UInt64) -> [String] {
            guard let list = hosts.removeValue(forKey: connection) else { return [] }
            order.removeAll { $0 == connection }
            return list
        }
    }

    /// What `record` of a bound VM says for `setRefusedHost`: the calls to make now, each a host,
    /// a port and the plain mark. Kept state is in `pending`.
    static func refusals(
        _ record: GatewayRecord, pending: inout RefusedExchanges
    ) -> [(host: String, port: Int?, plain: Bool)] {
        switch (record.helper, record.message) {
        case (.netstack, .connection(let c)):
            guard c.networkProtocol == "dns", c.status == "refused",
                c.reason == refusedNameReason, !c.name.isEmpty
            else { return [] }
            return [(c.name, nil, false)]
        case (.proxy, .exchange(let e)):
            if e.decision == "blocked", e.reason == noRuleReason, !e.host.isEmpty {
                pending.add(connection: e.connectionId, host: e.host)
            }
            return []
        case (.proxy, .connection(let c)):
            let hosts = pending.take(connection: c.id)
            guard !hosts.isEmpty, (1...65_535).contains(c.port),
                c.networkProtocol == "http" || c.networkProtocol == "https"
            else { return [] }
            let plain = c.networkProtocol == "http"
            return hosts.map { ($0, c.port, plain) }
        default:
            return []
        }
    }

    /// The turn signal of `event`, nil for an event that is neither.
    static func turnSignal(of event: GatewayEvent) -> TurnSignal? {
        if !turnEnds(in: [event]).isEmpty { return .ended }
        if event.origin == "request", event.attrs["side"] == nil { return .began }
        return nil
    }

    /// The runs and turns of the events in `chunk` that end a turn.
    static func turnEnds(in chunk: [GatewayEvent]) -> [Int?] {
        chunk.compactMap { event in
            guard event.kind == "context", event.origin == "response",
                event.attrs["stopReason"] == .string("end_turn"), event.attrs["side"] == nil
            else { return nil }
            if case .int(let turn)? = event.attrs["turn"] { return .some(Int(clamping: turn)) }
            return .some(nil)
        }
    }

    /// The counts so far.
    public var counters: Counters { state.withLock { $0.counters } }

    /// Writes the records of `vm` from now on under `run`.
    public func bind(vm: VMID, run: RunID) {
        state.withLock { s in
            if s.bindings[vm] != run {
                s.dropTotals[vm] = nil
                s.captures[vm]?.clear()
                s.refusedExchanges[vm] = nil
            }
            s.bindings[vm] = run
            s.unboundLogged.remove(vm)
        }
    }

    /// Stops writing the records of `vm` and returns once the records it already took are
    /// written. Records that arrive later are counted as unbound.
    public func unbind(vm: VMID) async {
        state.withLock { s in
            s.bindings[vm] = nil
            s.dropTotals[vm] = nil
            // Captures of a run that ends are dropped (E25). Exchanges already taken are written.
            s.captures[vm]?.clear()
            s.refusedExchanges[vm] = nil
        }
        await flush()
    }

    /// Writes every record taken so far and returns when they are written.
    public func flush() async {
        await startFlush().value
    }

    /// Takes one record of a helper of `vm`. Never waits for the database.
    public func receive(vm: VMID, record: GatewayRecord) {
        if case .caCertificate = record.message { return }
        activity.withLock { $0 }?(vm)
        if case .event(let event) = record.message, record.helper == .proxy,
            let signal = Self.turnSignal(of: event)
        {
            turnSignal.withLock { $0 }?(vm, signal)
        }
        var lines: [String] = []
        var refused: (run: RunID, list: [(host: String, port: Int?, plain: Bool)])?
        let next: Next = state.withLock { s in
            guard let run = s.bindings[vm] else {
                s.counters.unbound += 1
                if s.unboundLogged.count < Self.maxUnboundVMsLogged,
                    s.unboundLogged.insert(vm).inserted
                {
                    lines.append(
                        "gateway records: \(vm.rawValue) has no run; its records are not stored")
                }
                // A build VM has no run, so a refused connection would leave no trace and a
                // failed build no reason. A bounded number of them goes to the log.
                if s.unboundFaultLines < Self.maxUnboundFaultLines,
                    let fault = Self.faultLine(record.message)
                {
                    s.unboundFaultLines += 1
                    lines.append("gateway records: \(vm.rawValue) \(record.helper.name): \(fault)")
                }
                return .nothing
            }
            // Stage C: a refused name or request of a bound run may become an access request.
            let found = Self.refusals(record, pending: &s.refusedExchanges[vm, default: .init()])
            if !found.isEmpty { refused = (run, found) }
            // Logging plan: a refused connection or a blocked request of a run is one line in
            // the system log too, with the host and the reason, never a path or a header.
            if let fault = Self.faultLine(record.message) {
                Self.systemLog.notice(
                    "run \(run.rawValue, privacy: .public) \(record.helper.name, privacy: .public): \(fault, privacy: .public)"
                )
            }
            let item: Item
            switch record.message {
            case .connection(let c): item = .connection(record.helper, c)
            case .exchange(let e):
                var taken: CaptureJoin.Taken?
                if e.captureKey != 0, record.helper == .proxy {
                    taken = s.captures[vm]?.take(e.captureKey)
                }
                item = .exchange(record.helper, e, taken)
            case .event(let e):
                guard record.helper == .proxy else {
                    s.counters.refused += 1
                    return .nothing
                }
                item = .event(record.helper, e)
            case .capture(let c):
                guard record.helper == .proxy else {
                    s.counters.refused += 1
                    return .nothing
                }
                let before = s.captures[vm]?.dropTotal ?? 0
                s.captures[vm, default: CaptureJoin()].add(c)
                s.counters.captureDrops += (s.captures[vm]?.dropTotal ?? 0) - before
                return .nothing
            case .alert(let a): item = .alert(record.helper, a)
            case .dropCounters(let counters):
                item = .drops(Self.updateDrops(&s, vm, record.helper, counters, limits))
            case .caCertificate: return .nothing
            }
            var queued = s.queued[vm, default: Queued()]
            let full =
                item.isAlert
                ? queued.alerts >= limits.maxQueuedAlertsPerVM
                : queued.records >= limits.maxQueuedRecordsPerVM
            if full {
                if case .exchange(_, _, let taken?) = item { Self.release(&s, vm, taken.size) }
                s.counters.overflow += 1
                s.overflowSinceLog += 1
                let now = ContinuousClock.now
                if s.lastOverflowLog.map({ now - $0 >= limits.overflowLogInterval }) ?? true {
                    lines.append(
                        "gateway records: queue full, \(s.overflowSinceLog) records dropped "
                            + "(latest from \(vm.rawValue))")
                    s.overflowSinceLog = 0
                    s.lastOverflowLog = now
                }
                return .nothing
            }
            if item.isAlert { queued.alerts += 1 } else { queued.records += 1 }
            s.queued[vm] = queued
            s.pending.append(Entry(vm: vm, run: run, item: item))
            if s.pending.count >= limits.batchRecords { return .flushNow }
            return s.timer == nil ? .armTimer : .nothing
        }
        for line in lines { log(line) }
        if let refused, let handler = refusedHost.withLock({ $0 }) {
            for item in refused.list { handler(refused.run, item.host, item.port, item.plain) }
        }
        switch next {
        case .nothing: break
        case .flushNow: _ = startFlush()
        case .armTimer: armTimer()
        }
    }

    // MARK: Queue

    /// The bytes of a taken exchange are written or dropped; the join stops counting them.
    private static func release(_ s: inout State, _ vm: VMID, _ size: Int) {
        guard var join = s.captures[vm] else { return }
        s.captures[vm] = nil
        join.release(size)
        if join.openExchanges > 0 || join.heldBytes > 0 { s.captures[vm] = join }
    }

    /// Keeps the helper's totals and returns the summed rows of the kinds it reported.
    private static func updateDrops(
        _ s: inout State, _ vm: VMID, _ helper: GatewayHelper,
        _ counters: [GatewayDropCounter], _ limits: Limits
    ) -> [GatewayDropCounter] {
        var totals = s.dropTotals[vm, default: [:]]
        var kinds: [String] = []
        for counter in counters {
            let key = DropKey(helper: helper, kind: counter.kind)
            if totals[key] == nil && totals.count >= limits.maxDropKindsPerVM {
                s.counters.dropKindOverflow += 1
                continue
            }
            totals[key] = counter
            kinds.append(counter.kind)
        }
        s.dropTotals[vm] = totals
        return kinds.map { kind in
            var sum = GatewayDropCounter(kind: kind, packets: 0, firstTs: 0, lastTs: 0)
            for helper in GatewayHelper.allCases {
                guard let c = totals[DropKey(helper: helper, kind: kind)] else { continue }
                // Each total is at most 2^53 - 1 (wire), so three never overflow.
                sum.packets += c.packets
                if c.firstTs != 0 && (sum.firstTs == 0 || c.firstTs < sum.firstTs) {
                    sum.firstTs = c.firstTs
                }
                sum.lastTs = max(sum.lastTs, c.lastTs)
            }
            return sum
        }
    }

    private func armTimer() {
        let interval = limits.flushInterval
        state.withLock { s in
            guard s.timer == nil else { return }
            s.timer = Task { [weak self] in
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let empty = self.state.withLock { s in
                    s.timer = nil
                    return s.pending.isEmpty
                }
                if !empty { _ = self.startFlush() }
            }
        }
    }

    /// Takes everything pending and writes it after the batches before it, so rows land in
    /// the order their records arrived.
    private func startFlush() -> Task<Void, Never> {
        state.withLock { s in
            s.timer?.cancel()
            s.timer = nil
            let batch = s.pending
            s.pending = []
            let previous = s.tail
            let task = Task {
                await previous?.value
                await self.write(batch)
            }
            s.tail = task
            return task
        }
    }

    // MARK: Writes

    private struct Outcome: Sendable {
        var written = 0
        var failed = 0
        var firstError: String?
    }

    /// Stores the parts of a captured exchange and the text of an event as blobs of the run, and
    /// returns their hashes by the name the event's `blobs` gives them.
    private func storeBlobs(of entry: Entry) async -> (shas: [String: String], failures: Int) {
        var shas: [String: String] = [:]
        var failures = 0
        var wanted: [(name: String, data: Data)] = []
        switch entry.item {
        case .exchange(_, _, let taken?):
            for part in CaptureJoin.Part.allCases {
                if let joined = taken.parts[part] { wanted.append((part.blobName, joined.bytes)) }
            }
        case .event(_, let e) where !e.text.isEmpty:
            wanted.append(("text", Data(e.text.utf8)))
        default:
            break
        }
        for (name, data) in wanted {
            guard let blobs else {
                failures += 1
                continue
            }
            do {
                shas[name] = try await blobs.store(data, for: entry.run)
            } catch {
                failures += 1
            }
        }
        return (shas, failures)
    }

    private func write(_ batch: [Entry]) async {
        guard !batch.isEmpty else { return }
        var start = 0
        while start < batch.count {
            let chunk = Array(batch[start..<min(start + limits.batchRecords, batch.count)])
            start += chunk.count
            // The blobs are stored first, each in its own transaction (the one of `BlobRefs`),
            // so an event never names a blob that is not there. If the row then fails, the
            // blob stays referenced by its run and goes with the run's other blobs.
            var shas: [[String: String]] = []
            var blobFailures = 0
            for entry in chunk {
                let stored = await storeBlobs(of: entry)
                shas.append(stored.shas)
                blobFailures += stored.failures
            }
            let named = shas
            let outcome: Outcome
            do {
                outcome = try await database.write { db in
                    var outcome = Outcome()
                    for (index, entry) in chunk.enumerated() {
                        do {
                            try db.writeGatewayEntry(entry.run, entry.item, blobs: named[index])
                            outcome.written += 1
                        } catch {
                            outcome.failed += 1
                            if outcome.firstError == nil { outcome.firstError = "\(error)" }
                        }
                    }
                    return outcome
                }
            } catch {
                outcome = Outcome(written: 0, failed: chunk.count, firstError: "\(error)")
            }
            if outcome.failed > 0 {
                log(
                    "gateway records: \(outcome.failed) of \(chunk.count) rows not written: "
                        + (outcome.firstError ?? "unknown error"))
            }
            for entry in chunk {
                if case .alert(_, let alert) = entry.item { onAlert(entry.run, alert) }
                if case .event(_, let event) = entry.item,
                    let turn = Self.turnEnds(in: [event]).first, outcome.written > 0,
                    let handler = turnEnd.withLock({ $0 })
                {
                    handler(entry.run, turn)
                }
            }
            state.withLock { s in
                s.counters.writtenRows += outcome.written
                s.counters.failedRows += outcome.failed
                s.counters.blobFailures += blobFailures
                for entry in chunk {
                    if case .exchange(_, _, let taken?) = entry.item {
                        Self.release(&s, entry.vm, taken.size)
                    }
                    guard var queued = s.queued[entry.vm] else { continue }
                    if entry.item.isAlert {
                        queued.alerts -= 1
                    } else {
                        queued.records -= 1
                    }
                    s.queued[entry.vm] =
                        queued.records <= 0 && queued.alerts <= 0 ? nil : queued
                }
            }
        }
    }
}

// The SQL of the sink. Every value is a bound parameter; no statement text is built from a
// helper's data.
extension GRDB.Database {
    /// One record in its own savepoint, so a record that fails leaves no part of itself and
    /// the rest of the batch is still written.
    fileprivate func writeGatewayEntry(
        _ run: RunID, _ item: RecordSink.Item, blobs: [String: String]
    ) throws {
        try inSavepoint {
            try writeGatewayItem(run, item, blobs: blobs)
            return .commit
        }
    }

    private func writeGatewayItem(
        _ run: RunID, _ item: RecordSink.Item, blobs: [String: String]
    ) throws {
        switch item {
        case .connection(let helper, let c): try upsertGatewayConnection(run, helper, c)
        case .exchange(let helper, let e, let taken):
            try upsertGatewayExchange(run, helper, e, taken: taken, blobs: blobs)
        case .event(_, let e): try insertGatewayEvent(run, e, blobs: blobs)
        case .drops(let counters):
            for counter in counters { try replaceGatewayDropCounter(run, counter) }
        case .alert(let helper, let a): try insertGatewayAlert(run, helper, a)
        }
    }

    /// A later record of the same connection replaces the gateway's columns; `pid` and
    /// `pidTrust` belong to other writers and are kept.
    private func upsertGatewayConnection(
        _ run: RunID, _ helper: GatewayHelper, _ c: GatewayConnection
    ) throws {
        let isNew = try !connectionExists(run, RecordSink.storedID(helper, c.id))
        try execute(
            sql: """
                INSERT INTO connections (runId, id, startTs, endTs, protocol, visibility, name,
                    address, port, sni, alpn, bytesUp, bytesDown, packetsUp, packetsDown, status,
                    ruleId, reason)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (runId, id) DO UPDATE SET
                    startTs = excluded.startTs, endTs = excluded.endTs,
                    protocol = excluded.protocol, visibility = excluded.visibility,
                    name = excluded.name, address = excluded.address, port = excluded.port,
                    sni = excluded.sni, alpn = excluded.alpn, bytesUp = excluded.bytesUp,
                    bytesDown = excluded.bytesDown, packetsUp = excluded.packetsUp,
                    packetsDown = excluded.packetsDown, status = excluded.status,
                    ruleId = excluded.ruleId, reason = excluded.reason
                """,
            arguments: [
                run.rawValue, RecordSink.storedID(helper, c.id), c.startTs,
                c.endTs == 0 ? nil : c.endTs, c.networkProtocol, c.visibility,
                Self.text(c.name), Self.text(c.address), c.port == 0 ? nil : c.port,
                Self.text(c.sni), Self.text(c.alpn), Self.count(c.bytesUp),
                Self.count(c.bytesDown), Self.count(c.packetsUp), Self.count(c.packetsDown),
                c.status, Self.text(c.ruleId), Self.text(c.reason),
            ])
        // A repeated record of the same connection updates the row and adds no second event.
        if isNew, let event = Self.connectionEvent(run, helper, c) {
            try appendEvent(event)
        }
    }

    /// The decision is `allowed` or `blocked` (the wire refuses anything else), so the
    /// `blocked` column holds it in full. `requestBlob` and `responseBlob` hold the hashes of the
    /// captured bodies when there are any (ruling E25); `timings` and `tls` stay empty.
    private func upsertGatewayExchange(
        _ run: RunID, _ helper: GatewayHelper, _ e: GatewayExchange,
        taken: CaptureJoin.Taken?, blobs: [String: String]
    ) throws {
        let isNew = try !exchangeExists(run, RecordSink.storedID(helper, e.id))
        try execute(
            sql: """
                INSERT INTO exchanges (runId, id, connectionId, ts, method, host, path, status,
                    bytesUp, bytesDown, durationMs, ruleId, blocked, reason, requestBlob,
                    responseBlob)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (runId, id) DO UPDATE SET
                    connectionId = excluded.connectionId, ts = excluded.ts,
                    method = excluded.method, host = excluded.host, path = excluded.path,
                    status = excluded.status, bytesUp = excluded.bytesUp,
                    bytesDown = excluded.bytesDown, durationMs = excluded.durationMs,
                    ruleId = excluded.ruleId, blocked = excluded.blocked,
                    reason = excluded.reason,
                    requestBlob = COALESCE(excluded.requestBlob, requestBlob),
                    responseBlob = COALESCE(excluded.responseBlob, responseBlob)
                """,
            arguments: [
                run.rawValue, RecordSink.storedID(helper, e.id),
                RecordSink.storedID(helper, e.connectionId), e.ts, e.method, e.host, e.path,
                e.status == 0 ? nil : e.status, Self.count(e.bytesUp), Self.count(e.bytesDown),
                Self.count(e.durationMs), Self.text(e.ruleId), e.decision == "blocked" ? 1 : 0,
                Self.text(e.reason), blobs["requestBody"], blobs["responseBody"],
            ])
        // A request shows when it ends (ruling E7); a repeated record adds no second event.
        if isNew {
            var event = Self.exchangeEvent(run, helper, e)
            if !blobs.isEmpty {
                event.blobs = .object(blobs.mapValues { .string($0) })
                if case .object(var attrs)? = event.attrs, let taken {
                    if taken.parts[.requestBody]?.cut == true { attrs["requestBodyCut"] = .int(1) }
                    if taken.parts[.responseBody]?.cut == true {
                        attrs["responseBodyCut"] = .int(1)
                    }
                    event.attrs = .object(attrs)
                }
            }
            try appendEvent(event)
        }
    }

    private func connectionExists(_ run: RunID, _ id: Int64) throws -> Bool {
        try Int.fetchOne(
            self, sql: "SELECT 1 FROM connections WHERE runId = ? AND id = ?",
            arguments: [run.rawValue, id]) != nil
    }

    private func exchangeExists(_ run: RunID, _ id: Int64) throws -> Bool {
        try Int.fetchOne(
            self, sql: "SELECT 1 FROM exchanges WHERE runId = ? AND id = ?",
            arguments: [run.rawValue, id]) != nil
    }

    private func replaceGatewayDropCounter(_ run: RunID, _ c: GatewayDropCounter) throws {
        try execute(
            sql: """
                INSERT INTO drop_counters (runId, kind, packets, firstTs, lastTs)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (runId, kind) DO UPDATE SET
                    packets = excluded.packets, firstTs = excluded.firstTs,
                    lastTs = excluded.lastTs
                """,
            arguments: [
                run.rawValue, c.kind, Self.count(c.packets), c.firstTs == 0 ? nil : c.firstTs,
                c.lastTs == 0 ? nil : c.lastTs,
            ])
    }

    /// An `event` record of `av-proxy` (rulings E19 to E23, trust contract section 5). The
    /// wire decoder has checked every field. The event is inserted once and never updated
    /// (E20). A text is a blob named `text`; its first 8 KiB go to the full-text table.
    private func insertGatewayEvent(
        _ run: RunID, _ e: GatewayEvent, blobs: [String: String]
    ) throws {
        // The wire allows only these kinds and statuses; the sink checks again, because `alert`
        // and `blocked` are valid names of the table that a model API must never write.
        guard let kind = EventKind(rawValue: e.kind),
            [.system, .user, .assistant, .tool, .context].contains(kind),
            let status = EventStatus(rawValue: e.status), status != .blocked,
            e.origin == "request" || e.origin == "response"
        else { throw AviaryError(.invalidState, message: "An event record has an unknown form.") }
        var attrs: [String: RecordJSON] = [:]
        for (key, value) in e.attrs {
            switch value {
            case .string(let text): attrs[key] = .string(text)
            case .int(let number): attrs[key] = .int(number)
            }
        }
        // The sink's own keys win over the sender's. The MCP groups (amendment C44) come only
        // from the record's checked list, never from an attr of the same name.
        attrs[TraceKeys.mcpServers] = nil
        if !e.mcpServers.isEmpty {
            attrs[TraceKeys.mcpServers] = .array(
                e.mcpServers.map {
                    .object([
                        "server": .string($0.server), "tools": .int($0.tools),
                        "bytes": .int($0.bytes),
                    ])
                })
        }
        attrs["origin"] = .string(e.origin)
        if e.textCut { attrs["textCut"] = .int(1) }
        let event = Event(
            runId: run, id: 0, ts: e.ts, kind: kind, source: .hostGateway,
            trust: e.origin == "request" ? .agent : .host,
            toolUseId: e.toolUseId.isEmpty ? nil : e.toolUseId,
            summary: Event.truncatedSummary(e.summary), status: status, attrs: .object(attrs),
            blobs: blobs.isEmpty ? nil : .object(blobs.mapValues { .string($0) }))
        try appendEvent(event, searchContent: e.text.isEmpty ? nil : Self.searchPrefix(e.text))
    }

    /// The most bytes of an event's text that go to the full-text table.
    static let maxSearchBytes = 8 << 10

    /// The first `maxSearchBytes` of `text`, cut at a character.
    private static func searchPrefix(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var size = 0
        for scalar in text.unicodeScalars {
            size += String(scalar).utf8.count
            if size > maxSearchBytes { break }
            out.append(scalar)
        }
        return String(out)
    }

    /// Spec is silent: how a gateway alert is stored. It is an `events` row of kind `alert`,
    /// source `host.gateway`, trust `host` (the helper is a host process) and status
    /// `blocked`, with the alert's fields in `attrs`. `appendEvent` gives it the next id of the
    /// run in this write transaction. `prevHash` and `hash` stay empty until wave 3 of M5.
    private func insertGatewayAlert(
        _ run: RunID, _ helper: GatewayHelper, _ a: GatewayAlert
    ) throws {
        var attrs: [String: RecordJSON] = [
            "alert": .string(a.kind), "host": .string(a.host), "helper": .string(helper.name),
            "detail": .string(a.detail),
        ]
        if !a.slot.isEmpty { attrs["slot"] = .string(a.slot) }
        if a.connectionId != 0 {
            attrs["connectionId"] = .int(RecordSink.storedID(helper, a.connectionId))
        }
        if a.exchangeId != 0 {
            attrs["exchangeId"] = .int(RecordSink.storedID(helper, a.exchangeId))
        }
        let event = Event(
            runId: run, id: 0, ts: a.ts, kind: .alert, source: .hostGateway,
            trust: .host,
            summary: Event.truncatedSummary("Network alert: \(a.kind) to \(a.host), blocked"),
            status: .blocked, attrs: .object(attrs))
        try appendEvent(event, searchContent: a.detail)
    }

    // MARK: Events of ruling E4
    //
    // The text of a helper (host, path, reason) is guest-controlled. It goes into a summary cut
    // to 200 scalars and into `attrs` as JSON strings, and from there into bound parameters
    // only. The id is 0 here; `appendEvent` gives the real one.

    /// Spec is silent: the event of an exchange. `net` with status `ok`, or `error` when the
    /// server did not answer or answered 400 or more; `blocked` with status `blocked` when the
    /// gateway blocked the request. The time is the request's start and `endTs` its end.
    fileprivate static func exchangeEvent(
        _ run: RunID, _ helper: GatewayHelper, _ e: GatewayExchange
    ) -> Event {
        let target = "\(e.method) \(e.host)\(e.path)"
        let blocked = e.decision == "blocked"
        let summary: String
        let status: EventStatus
        if blocked {
            summary = "\(target) · blocked"
            status = .blocked
        } else {
            let code = e.status == 0 ? "no response" : "\(e.status)"
            summary = "\(target) · \(code) · \(byteText(e.bytesDown))"
            status = e.status == 0 || e.status >= 400 ? .error : .ok
        }
        var attrs: [String: RecordJSON] = [
            "protocol": .string("http"), "method": .string(e.method),
            "status": .int(Int64(e.status)),
            "bytesUp": .int(count(e.bytesUp)), "bytesDown": .int(count(e.bytesDown)),
            "durationMs": .int(count(e.durationMs)),
            "connectionId": .int(RecordSink.storedID(helper, e.connectionId)),
            "exchangeId": .int(RecordSink.storedID(helper, e.id)),
            "decision": .string(e.decision),
        ]
        put(&attrs, "host", e.host, limit: maxAttrHostScalars)
        put(&attrs, "path", e.path, limit: maxAttrPathScalars)
        if !e.ruleId.isEmpty { attrs["ruleId"] = .string(e.ruleId) }
        if !e.reason.isEmpty { put(&attrs, "reason", e.reason, limit: maxAttrReasonScalars) }
        return Event(
            runId: run, id: 0, ts: e.ts, endTs: endTime(e.ts, millis: e.durationMs),
            kind: blocked ? .blocked : .net, source: .hostGateway, trust: .host,
            summary: Event.truncatedSummary(summary), status: status, attrs: .object(attrs))
    }

    /// The most scalars of a path, a host and a reason kept in an event's `attrs`. The full
    /// text stays in the `exchanges` and `connections` rows. A cut value is marked with a
    /// `pathCut`, `hostCut` or `reasonCut` member set to true (review A-3).
    static let maxAttrPathScalars = 1024
    static let maxAttrHostScalars = 256
    static let maxAttrReasonScalars = 512

    /// Adds `text` under `key`, cut to `limit` scalars, and `<key>Cut` when it was cut.
    private static func put(
        _ attrs: inout [String: RecordJSON], _ key: String, _ text: String, limit: Int
    ) {
        var cut = String.UnicodeScalarView()
        cut.append(contentsOf: text.unicodeScalars.prefix(limit))
        attrs[key] = .string(String(cut))
        if text.unicodeScalars.count > limit { attrs[key + "Cut"] = .bool(true) }
    }

    /// Spec is silent: the event of a connection record, or nil when its exchanges tell the
    /// story (review A-1). A `dns` event for a DNS flow. A `blocked` event only for a flow the
    /// policy blocked (visibility `blocked` or `dropped`, status `blocked` or `refused`). A
    /// `net` event for a completed flow the gateway did not read (`metadata-only`). A flow that
    /// ended `reset`, `timed-out` or otherwise failed gets one `net` event with status `error`
    /// that names the end, unless it was inspected and carried data (`bytesDown > 0`), because
    /// its exchanges then show it and an idle keep-alive that times out is not an error.
    fileprivate static func connectionEvent(
        _ run: RunID, _ helper: GatewayHelper, _ c: GatewayConnection
    ) -> Event? {
        let refused =
            c.visibility == "blocked" || c.visibility == "dropped" || c.status == "blocked"
            || c.status == "refused"
        let failed = refused || c.status != "completed"
        let host = c.name.isEmpty ? c.address : c.name
        let target = c.port == 0 ? host : "\(host):\(c.port)"
        let kind: EventKind
        let summary: String
        var status = EventStatus.ok
        if c.networkProtocol == "dns" {
            kind = .dns
            summary = failed ? "DNS \(host) · \(c.status)" : "DNS \(host)"
        } else if refused {
            kind = .blocked
            summary = "Blocked \(c.networkProtocol) \(target) · \(c.status)"
        } else if failed {
            if c.visibility == "inspected" && c.bytesDown > 0 { return nil }
            kind = .net
            let end = c.status.replacingOccurrences(of: "-", with: " ")
            summary = "\(c.networkProtocol) \(target) · \(end)"
        } else if c.visibility == "metadata-only" {
            kind = .net
            summary =
                "\(c.networkProtocol.uppercased()) \(target) · "
                + byteText(c.bytesUp &+ c.bytesDown)
        } else {
            return nil
        }
        if failed { status = refused ? .blocked : .error }
        var attrs: [String: RecordJSON] = [
            "protocol": .string(c.networkProtocol), "visibility": .string(c.visibility),
            "port": .int(Int64(c.port)),
            "bytesUp": .int(count(c.bytesUp)), "bytesDown": .int(count(c.bytesDown)),
            "status": .string(c.status),
            "connectionId": .int(RecordSink.storedID(helper, c.id)),
        ]
        put(&attrs, "host", host, limit: maxAttrHostScalars)
        if !c.address.isEmpty { attrs["address"] = .string(c.address) }
        if !c.ruleId.isEmpty { attrs["ruleId"] = .string(c.ruleId) }
        if !c.reason.isEmpty { put(&attrs, "reason", c.reason, limit: maxAttrReasonScalars) }
        return Event(
            runId: run, id: 0, ts: c.startTs, endTs: c.endTs == 0 ? nil : c.endTs, kind: kind,
            source: .hostGateway, trust: .host, summary: Event.truncatedSummary(summary),
            status: status, attrs: .object(attrs))
    }

    /// `start` plus `millis` milliseconds in microseconds; nil for no duration or an overflow.
    private static func endTime(_ start: Int64, millis: UInt64) -> Int64? {
        guard millis > 0, millis <= UInt64(Int64.max / 1000) else { return nil }
        let (end, overflow) = start.addingReportingOverflow(Int64(millis) * 1000)
        return overflow ? nil : end
    }

    /// A size as `512 B`, `1.2 MB` (units of 1024), always with one decimal above a byte.
    fileprivate static func byteText(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let tenths = Int((value * 10).rounded())
        return "\(tenths / 10).\(tenths % 10) \(units[unit])"
    }

    private static func text(_ value: String) -> String? { value.isEmpty ? nil : value }

    /// The wire keeps every count at or below 2^53 - 1, so this never clamps in practice.
    private static func count(_ value: UInt64) -> Int64 { Int64(clamping: value) }
}
