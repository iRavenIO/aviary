import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import os

/// Writes the records of a run's three gateway helpers to `connections`, `exchanges`,
/// `drop_counters` and `events`. One sink serves every VM of the daemon.
///
/// Records are untrusted data from a sandboxed helper. The wire decoder has
/// already bounded and checked every field; the sink still writes with bound parameters only,
/// never logs a helper's text, and never holds more than a fixed number of records per VM.
///
/// `receive` is called on a helper's reader thread and never waits for the database while its
/// VM's queue has room: it takes one lock, appends to a bounded queue and returns. Writes go
/// through an `EventCommitter`, one transaction per batch, in the order the records arrived.
/// When the VM's queue is full the sink drops nothing: the reader thread waits
/// until there is room, so the helper waits on a full socket. An unbind of the VM, the sink's
/// `close` and the gateway's `RecordRelease` let every waiting reader go.
///
/// Identity. Each helper numbers its own connections and exchanges, and both tables are keyed
/// by `(runId, id)` with no helper column. The stored id is the helper's id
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
/// Alerts become an `events` row (kind `alert`, source `host.gateway`, status
/// `blocked`) and always go to `onAlert`, after the write, whether or not the write succeeded.
/// `caCertificate` records are not the sink's business and are ignored.
///
/// Events and captures. An `event` record from `av-proxy`
/// becomes one row of `events` through `appendEvent`: source `host.gateway`, trust `agent` for
/// what the agent sent (origin `request`) and `host` for what the answer said (origin
/// `response`). A text goes to a blob named `text`. No event is updated after its insert
/// `capture` chunks are joined in memory (`CaptureJoin`, bounded) and stored as blobs of
/// the `net` or `blocked` event of the exchange whose `captureKey` names them. The sink never
/// reads these bytes. Only `av-proxy` sends either record; from another helper they are refused.
/// With `run.network.recordBodies: false` the body parts are let go as they arrive, before any
/// file is written; the headers, the metadata and the events of the conversation stay.
public final class RecordSink: Sendable {
    // Starting values in named constants; chosen by us.

    /// The shortest time between the starts of two batches.
    public static let commitFloor: Duration = .milliseconds(5)
    /// The longest a commit may take before the log counts as slow.
    public static let commitCeiling: Duration = .milliseconds(250)
    /// The committer holds at most the queues of this many VMs, so one VM's
    /// full queue never fills it for another.
    public static let maxVMs = 64
    /// How long a waiting reader sleeps before it looks again, when no wake-up reaches it.
    static let roomPoll: TimeInterval = 0.05
    /// The most records of one VM waiting or being written. With the wire's limit of 2000
    /// records a second per run, this is one second of records, about 20 MiB at the largest
    /// record size.
    public static let maxQueuedRecordsPerVM = 2048
    /// Alerts have their own small queue, so a flood of other records cannot crowd one out.
    public static let maxQueuedAlertsPerVM = 64
    /// The most (helper, kind) drop totals the sink keeps for one VM.
    public static let maxDropKindsPerVM = 256
    /// Records not kept after their reader was released are reported at most once in this
    /// interval.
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
        public var commitFloor: Duration
        public var commitCeiling: Duration
        public var maxQueuedRecordsPerVM: Int
        public var maxQueuedAlertsPerVM: Int
        public var maxDropKindsPerVM: Int
        public var overflowLogInterval: Duration

        public static let standard = Limits(
            commitFloor: RecordSink.commitFloor, commitCeiling: RecordSink.commitCeiling,
            maxQueuedRecordsPerVM: RecordSink.maxQueuedRecordsPerVM,
            maxQueuedAlertsPerVM: RecordSink.maxQueuedAlertsPerVM,
            maxDropKindsPerVM: RecordSink.maxDropKindsPerVM,
            overflowLogInterval: RecordSink.overflowLogInterval)

        public init(
            commitFloor: Duration, commitCeiling: Duration, maxQueuedRecordsPerVM: Int,
            maxQueuedAlertsPerVM: Int, maxDropKindsPerVM: Int, overflowLogInterval: Duration
        ) {
            self.commitFloor = commitFloor
            self.commitCeiling = commitCeiling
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
        /// Records not kept because their VM's queue was full when the reader had been
        /// released (the gateway stopped) or the sink was closed.
        public var released = 0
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
        /// Blobs that could not be stored because the sink has no blob folder; the event is
        /// written without them. A blob whose write fails fails its whole batch instead.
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
        /// The VMs whose run keeps no bodies (`run.network.recordBodies: false`).
        var withoutBodies: Set<VMID> = []
        var queued: [VMID: Queued] = [:]
        var dropTotals: [VMID: [DropKey: GatewayDropCounter]] = [:]
        var captures: [VMID: CaptureJoin] = [:]
        /// The hosts of blocked exchanges ("no rule matches") of each VM by connection, kept
        /// until the proxy's record of the connection gives the port and the scheme.
        var refusedExchanges: [VMID: RefusedExchanges] = [:]
        /// The open SSH streams of each bound VM by connection id.
        var sshStreams: [VMID: [UInt64: OpenSSHStream]] = [:]
        var unboundLogged: Set<VMID> = []
        var unboundFaultLines = 0
        var releasedSinceLog = 0
        var lastReleasedLog: ContinuousClock.Instant?
        var closed = false
        /// The log's state as the log health last reported it.
        var logState = LogHealthState.healthy
        /// VMs of runs whose project turned `failClosed` off: a slow or failed log
        /// does not hold their readers.
        var failOpen: Set<VMID> = []
        var counters = Counters()
        /// The losses not yet written as `loss` events, by run and `what`.
        /// A nil run is a loss with no run: it goes to `install_log`.
        var losses: [LossKey: LossSpan] = [:]
        /// A write of `losses` is due (one timer at a time).
        var lossWriteDue = false
        /// Failed writes of `losses` in a row, which plan another try.
        var lossRetries = 0
    }

    /// The run and the `what` of a pending loss.
    struct LossKey: Hashable, Sendable {
        let run: RunID?
        let what: String
    }

    /// How many records one pending loss covers and when they were lost (microseconds).
    struct LossSpan: Sendable, Equatable {
        var count: Int
        var fromTs: EpochMicroseconds
        var toTs: EpochMicroseconds
        /// The newest detail of the reason (the kind and error of an `event` loss).
        var detail: String? = nil

        static let maxCount = (1 << 53) - 1

        mutating func merge(_ other: LossSpan) {
            // Kept within the exact range of a JSON number (2^53 - 1).
            let (sum, overflow) = count.addingReportingOverflow(other.count)
            count = overflow ? Self.maxCount : min(sum, Self.maxCount)
            fromTs = min(fromTs, other.fromTs)
            toTs = max(toTs, other.toTs)
            if let newer = other.detail { detail = newer }
        }
    }

    /// The reason each `what` gives.
    static func lossReason(_ what: String, detail: String? = nil) -> String {
        let base = baseReason(what)
        guard let detail, !detail.isEmpty else { return base }
        return base + ": " + detail
    }

    private static func baseReason(_ what: String) -> String {
        switch what {
        case "queue": "records not kept after the gateway stopped or the sink closed"
        case "row": "rows that could not be written"
        case "blob": "blobs not stored: no blob folder, or a failed spool write"
        case "capture": "captured parts dropped for order or room"
        case "drop-kinds": "drop totals over the limit of kinds per VM"
        case "unbound": "records of a VM with no run"
        case "event": "events that could not be written"
        default: "records lost"
        }
    }

    /// Adds `count` records to the pending loss of `run` and `what`, and says through `kick`
    /// that a write of the losses must be planned.
    private static func noteLoss(
        _ s: inout State, run: RunID?, what: String, count: Int = 1, detail: String? = nil,
        kick: inout Bool
    ) {
        guard count > 0 else { return }
        let now = Date().epochMicroseconds
        let span = LossSpan(count: count, fromTs: now, toTs: now, detail: detail)
        s.losses[LossKey(run: run, what: what), default: LossSpan(count: 0, fromTs: now, toTs: now)]
            .merge(span)
        // Also after `close`, so a loss noted late is still written, or logged
        // with its count when the database is gone.
        if !s.lossWriteDue {
            s.lossWriteDue = true
            kick = true
        }
    }

    /// What one look at the queue of a record's VM decided.
    private enum Taken {
        case done, full
    }

    private let database: AviaryDatabase
    private let log: @Sendable (String) -> Void
    private let onAlert: @Sendable (RunID, GatewayAlert) -> Void
    private let limits: Limits
    /// Where captured parts and long texts go. Nil when the data folder cannot be opened, and
    /// then no blob is written. It is found from the database's own folder, so a
    /// sink can never reach a folder other than its database's.
    private let blobs: BlobRefs?
    private let state = Mutex(State())
    private let committer: EventCommitter<Entry>
    /// Waiting readers sleep on it; a write, an unbind and a close wake them.
    private let room = NSCondition()
    /// A test seam: runs before each batch is written.
    private let beforeCommit: (@Sendable () async -> Void)?
    /// Called when a whole batch could not be written (its transaction failed).
    private let onCommitFailure: @Sendable (String) -> Void
    /// Writes a loss with no run (`unbound`) inside the loss write's transaction.
    private let installLoss: InstallLossWriter

    /// Writes one loss with no run, inside the caller's transaction: its `what` and span.
    typealias InstallLossWriter =
        @Sendable (GRDB.Database, RunID?, String, LossSpan) throws -> Void
    /// Called after the batch that holds the end of a turn is written.
    private let turnEnd = Mutex<(@Sendable (RunID, Int?) -> Void)?>(nil)
    /// Called for each record of a VM, before it is stored.
    private let activity = Mutex<(@Sendable (VMID) -> Void)?>(nil)
    /// Called, in the order the records come, when an event of a VM begins or ends a turn.
    private let keyUse = Mutex<(@Sendable (RunID, GatewayKeyUse) -> Void)?>(nil)
    private let keyQuestion = Mutex<(@Sendable (RunID, GatewayKeyQuestion) -> Void)?>(nil)
    private let turnSignal = Mutex<(@Sendable (VMID, TurnSignal) -> Void)?>(nil)
    /// Called for a name or a request of a bound run that the host rules refused.
    private let refusedHost = Mutex<(@Sendable (RunID, String, Int?, Bool) -> Void)?>(nil)

    /// What an event of the proxy says about the agent's turn.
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
    ///   - onCommitTime: the duration of each commit, for the log health.
    public convenience init(
        database: AviaryDatabase,
        limits: Limits = .standard,
        log: @escaping @Sendable (String) -> Void,
        onAlert: @escaping @Sendable (RunID, GatewayAlert) -> Void = { _, _ in },
        onCommitTime: @escaping @Sendable (Duration) -> Void = { _ in },
        onCommitFailure: @escaping @Sendable (String) -> Void = { _ in },
        onCommitStalled: (@Sendable (CommitStall) -> Void)? = nil
    ) {
        self.init(
            database: database, limits: limits, log: log, onAlert: onAlert,
            onCommitTime: onCommitTime, onCommitFailure: onCommitFailure, beforeCommit: nil,
            onCommitStalled: onCommitStalled)
    }

    init(
        database: AviaryDatabase,
        limits: Limits,
        log: @escaping @Sendable (String) -> Void,
        onAlert: @escaping @Sendable (RunID, GatewayAlert) -> Void,
        onCommitTime: @escaping @Sendable (Duration) -> Void,
        onCommitFailure: @escaping @Sendable (String) -> Void = { _ in },
        beforeCommit: (@Sendable () async -> Void)?,
        installLoss: @escaping InstallLossWriter = RecordSink.installLogLoss,
        withoutBlobs: Bool = false,
        onCommitStalled: (@Sendable (CommitStall) -> Void)? = nil
    ) {
        self.installLoss = installLoss
        self.database = database
        self.limits = limits
        // `withoutBlobs` is a test seam: a sink whose blob folder could not be opened.
        self.blobs = withoutBlobs ? nil : Self.blobRefs(for: database)
        self.log = log
        self.onAlert = onAlert
        self.beforeCommit = beforeCommit
        self.onCommitFailure = onCommitFailure
        let owner = WeakSink()
        self.committer = EventCommitter(
            floor: limits.commitFloor, ceiling: limits.commitCeiling,
            capacity: (limits.maxQueuedRecordsPerVM + limits.maxQueuedAlertsPerVM) * Self.maxVMs,
            commit: { batch in await owner.sink?.commit(batch) },
            onCommitTime: onCommitTime, onCommitStalled: onCommitStalled)
        owner.sink = self
    }

    /// The committer's way back to its sink, without a cycle.
    private final class WeakSink: @unchecked Sendable {
        private let lock = NSLock()
        private weak var value: RecordSink?
        var sink: RecordSink? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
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
    /// the VM's network is in use, so its run is not idle. Only the VM id is passed, never
    /// the record. It runs on the caller of `receive` and must return at once.
    public func setActivity(_ handler: @escaping @Sendable (VMID) -> Void) {
        activity.withLock { $0 = handler }
    }

    /// Sets the function told of the first use of a key on a host by a bound run.
    public func setKeyUses(_ handler: @escaping @Sendable (RunID, GatewayKeyUse) -> Void) {
        keyUse.withLock { $0 = handler }
    }

    /// Sets the function that gets each key question of a bound run. It must return at once.
    public func setKeyQuestions(_ handler: @escaping @Sendable (RunID, GatewayKeyQuestion) -> Void)
    {
        keyQuestion.withLock { $0 = handler }
    }

    /// Sets the function told, in the order the records come and before they are stored, when an
    /// event of the proxy begins or ends the agent's turn. A request of the main thread
    /// begins it: the proxy sends the request's events once its body has ended, before the
    /// answer. The answer that ends a turn ends it. Only the VM id and the signal are passed,
    /// never the record. It runs on the caller of `receive` and must return at once.
    public func setTurnSignal(_ handler: @escaping @Sendable (VMID, TurnSignal) -> Void) {
        turnSignal.withLock { $0 = handler }
    }

    /// Sets the function told of a name or a request of a bound run that the host rules refused, so the daemon can ask the person. It gets the run, the host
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
    /// The reason of an SSH stream `av-proxy` refused because no rule matches it.
    static let sshNoRuleReason = "ssh refused: " + noRuleReason
    /// The most open SSH streams kept per VM. A further one is not listed.
    static let maxSSHStreamsPerVM = 512

    struct OpenSSHStream {
        var name: String
        var session: GatewaySSHSession?
    }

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
        case (.proxy, .connection(let c)) where c.networkProtocol == "ssh":
            // Only the missing rule raises a request: the deny list and the mode do not.
            guard c.status == "blocked", c.reason == sshNoRuleReason, c.port == 22,
                !c.name.isEmpty
            else { return [] }
            return [(c.name, 22, false)]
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

    /// For tests: the open exchanges of `vm`'s capture join and the bytes it holds.
    func captureState(vm: VMID) -> (open: Int, bytes: Int) {
        state.withLock { s in
            (s.captures[vm]?.openExchanges ?? 0, s.captures[vm]?.heldBytes ?? 0)
        }
    }

    /// Writes the records of `vm` from now on under `run`.
    public func bind(vm: VMID, run: RunID, recordBodies: Bool = true) {
        let kick = state.withLock { s in
            var kick = false
            if s.bindings[vm] != run {
                s.dropTotals[vm] = nil
                // Open parts of the run bound before are capture losses.
                let lost = s.captures[vm]?.clear() ?? 0
                if let old = s.bindings[vm] {
                    s.counters.captureDrops += lost
                    Self.noteLoss(&s, run: old, what: "capture", count: lost, kick: &kick)
                }
                s.refusedExchanges[vm] = nil
                s.sshStreams[vm] = nil
            }
            s.bindings[vm] = run
            if recordBodies { s.withoutBodies.remove(vm) } else { s.withoutBodies.insert(vm) }
            s.unboundLogged.remove(vm)
            return kick
        }
        if kick { planLossWrite() }
    }

    /// Stops writing the records of `vm` and returns once the records it already took are
    /// written. Records that arrive later, and those of readers that waited for room, are
    /// counted as unbound.
    public func unbind(vm: VMID) async {
        state.withLock { s in
            let run = s.bindings[vm]
            s.bindings[vm] = nil
            s.withoutBodies.remove(vm)
            s.failOpen.remove(vm)
            s.dropTotals[vm] = nil
            // Captures of a run that ends are dropped. Exchanges already taken are written.
            // Each open part is a capture loss of the run, written by the flush.
            let lost = s.captures[vm]?.clear() ?? 0
            if let run {
                var kick = false
                s.counters.captureDrops += lost
                Self.noteLoss(&s, run: run, what: "capture", count: lost, kick: &kick)
            }
            s.refusedExchanges[vm] = nil
            s.sshStreams[vm] = nil
        }
        wakeReaders()
        await flush()
    }

    /// The hosts the VMs of `run` have an open SSH stream to, sorted, each once.
    public func openSSHHosts(run: RunID) -> [String] {
        state.withLock { s in
            var hosts = Set<String>()
            for (vm, bound) in s.bindings where bound == run {
                hosts.formUnion(s.sshStreams[vm]?.values.map(\.name) ?? [])
            }
            return hosts.sorted()
        }
    }

    /// The open SSH streams of the VMs of `run` whose key exchange `av-proxy` reported. A
    /// stream past the listing limit is not there.
    public func openSSHSessions(run: RunID) -> [GatewaySSHSession] {
        state.withLock { s in
            var sessions: [GatewaySSHSession] = []
            for (vm, bound) in s.bindings where bound == run {
                for stream in (s.sshStreams[vm] ?? [:]).values {
                    if let session = stream.session { sessions.append(session) }
                }
            }
            return sessions.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }
    }

    /// Keeps the proof of an open stream of the same id and host. Only the first one counts.
    private func take(_ session: GatewaySSHSession, vm: VMID) {
        state.withLock { s in
            guard !s.closed, s.bindings[vm] != nil,
                let stream = s.sshStreams[vm]?[session.id], stream.name == session.name,
                stream.session == nil
            else { return }
            s.sshStreams[vm]?[session.id]?.session = session
        }
    }

    /// Keeps the open SSH streams of a bound VM. A second open of an id changes nothing, and
    /// the end of an unknown id is ignored.
    private func take(_ stream: GatewaySSHStream, vm: VMID) {
        state.withLock { s in
            guard !s.closed, s.bindings[vm] != nil else { return }
            if !stream.open {
                s.sshStreams[vm]?[stream.id] = nil
            } else if s.sshStreams[vm]?[stream.id] == nil,
                s.sshStreams[vm]?.count ?? 0 < Self.maxSSHStreamsPerVM
            {
                s.sshStreams[vm, default: [:]][stream.id] = OpenSSHStream(name: stream.name)
            }
        }
    }

    /// Writes every record taken so far and returns when they are written.
    public func flush() async {
        await committer.drain()
        await writeLosses()
    }

    /// Takes no record any more, lets every waiting reader go and returns once the records
    /// already taken are written. Records that arrive later are counted as `released`.
    /// The log health's new state. Wakes the readers, so a recovery lets them go.
    public func setLogState(_ state: LogHealthState) {
        room.lock()
        // When the log is healthy again (a Resume), the retries start over and the
        // losses that were kept while it failed are written, with no gateway traffic needed.
        let plan = self.state.withLock { s -> Bool in
            s.logState = state
            guard state == .healthy else { return false }
            s.lossRetries = 0
            guard !s.losses.isEmpty, !s.lossWriteDue else { return false }
            s.lossWriteDue = true
            return true
        }
        room.broadcast()
        room.unlock()
        if plan { planLossWrite() }
    }

    /// The VMs whose run has `failClosed` off.
    public var failOpenVMs: Set<VMID> { state.withLock { $0.failOpen } }

    /// Whether the run of `vm` has `failClosed` off.
    public func setFailOpen(vm: VMID, _ on: Bool) {
        state.withLock { s in
            if on { s.failOpen.insert(vm) } else { s.failOpen.remove(vm) }
        }
        wakeReaders()
    }

    private static func held(_ s: State, _ vm: VMID) -> Bool {
        guard !s.failOpen.contains(vm) else { return false }
        switch s.logState {
        case .healthy: return false
        case .slow: return s.queued[vm] != nil
        case .failed: return true
        }
    }

    public func close() async {
        state.withLock { $0.closed = true }
        wakeReaders()
        await flush()
    }

    private func wakeReaders() {
        room.lock()
        room.broadcast()
        room.unlock()
    }

    /// Whether a record of this kind takes a place in its VM's queue, and which queue.
    private static func queue(of record: GatewayRecord) -> (alert: Bool, queued: Bool) {
        switch record.message {
        case .connection, .exchange, .dropCounters: return (false, true)
        case .alert: return (true, true)
        case .event: return (false, record.helper == .proxy)
        case .capture, .caCertificate, .browserCookieSeen, .sshStream, .sshSession, .keyQuestion,
            .keyUse, .modelCallLimit, .modelGatewayCeiling:
            return (false, false)
        }
    }

    /// Takes one record of a helper of `vm`. Never waits for the database.
    public func receive(vm: VMID, record: GatewayRecord) {
        if case .caCertificate = record.message { return }
        if case .browserCookieSeen = record.message { return }
        activity.withLock { $0 }?(vm)
        // Live state only, no event and no row.
        if case .sshStream(let stream) = record.message {
            if record.helper == .proxy {
                take(stream, vm: vm)
            } else {
                state.withLock { $0.counters.refused += 1 }
            }
            return
        }
        if case .keyUse(let use) = record.message {
            if record.helper == .injector, let run = state.withLock({ $0.bindings[vm] }) {
                keyUse.withLock { $0 }?(run, use)
            }
            return
        }
        if case .keyQuestion(let question) = record.message {
            let run = state.withLock { s -> RunID? in
                guard record.helper == .injector, !s.closed, let run = s.bindings[vm] else {
                    s.counters.refused += 1
                    return nil
                }
                return run
            }
            if let run { keyQuestion.withLock { $0 }?(run, question) }
            return
        }
        if case .sshSession(let session) = record.message {
            if record.helper == .proxy {
                take(session, vm: vm)
            } else {
                state.withLock { $0.counters.refused += 1 }
            }
            return
        }
        if case .event(let event) = record.message, record.helper == .proxy,
            let signal = Self.turnSignal(of: event)
        {
            turnSignal.withLock { $0 }?(vm, signal)
        }
        let release = RecordRelease.current
        while true {
            var lines: [String] = []
            var kick = false
            var refused: (run: RunID, list: [(host: String, port: Int?, plain: Bool)])?
            room.lock()
            let decision: Taken = state.withLock { s in
                if s.closed {
                    Self.notKept(&s, vm, record, &lines, limits, kick: &kick)
                    return .done
                }
                guard let run = s.bindings[vm] else {
                    s.counters.unbound += 1
                    Self.noteLoss(&s, run: nil, what: "unbound", kick: &kick)
                    if s.unboundLogged.count < Self.maxUnboundVMsLogged,
                        s.unboundLogged.insert(vm).inserted
                    {
                        lines.append(
                            "gateway records: \(vm.rawValue) has no run; its records are not stored"
                        )
                    }
                    // A build VM has no run, so a refused connection would leave no trace and a
                    // failed build no reason. A bounded number of them goes to the log.
                    if s.unboundFaultLines < Self.maxUnboundFaultLines,
                        let fault = Self.faultLine(record.message)
                    {
                        s.unboundFaultLines += 1
                        lines.append(
                            "gateway records: \(vm.rawValue) \(record.helper.name): \(fault)")
                    }
                    return .done
                }
                // A full queue holds the reader here, before any of the record's effects.
                let place = Self.queue(of: record)
                if place.queued {
                    let queued = s.queued[vm, default: Queued()]
                    let full =
                        place.alert
                        ? queued.alerts >= limits.maxQueuedAlertsPerVM
                        : queued.records >= limits.maxQueuedRecordsPerVM
                    if full || !committer.hasRoom {
                        // A released reader still waits for room; only once the gateway's
                        // drain limit has passed is its record not kept.
                        guard release?.isExpired == true else { return .full }
                        Self.notKept(&s, vm, record, &lines, limits, kick: &kick)
                        return .done
                    }
                    // A slow log lets one record of the VM wait for a batch at a time; a
                    // failed log holds every reader until it recovers. A released reader goes on.
                    if Self.held(s, vm), release?.isReleased != true { return .full }
                }
                // A refused name or request of a bound run may become an access request.
                let found = Self.refusals(
                    record, pending: &s.refusedExchanges[vm, default: .init()])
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
                        // Parts that never ended, or never came, are losses.
                        var join = s.captures[vm] ?? CaptureJoin(store: blobs?.store)
                        let before = join.dropTotal
                        taken = join.take(e.captureKey)
                        let lost = join.dropTotal - before
                        s.captures[vm] = join
                        s.counters.captureDrops += lost
                        Self.noteLoss(&s, run: run, what: "capture", count: lost, kick: &kick)
                    }
                    item = .exchange(record.helper, e, taken)
                case .event(let e):
                    guard record.helper == .proxy else {
                        s.counters.refused += 1
                        return .done
                    }
                    item = .event(record.helper, e)
                case .capture(let c):
                    guard record.helper == .proxy else {
                        s.counters.refused += 1
                        return .done
                    }
                    let before = s.captures[vm]?.dropTotal ?? 0
                    s.captures[vm, default: CaptureJoin(store: blobs?.store)].add(
                        c, keepsBodies: !s.withoutBodies.contains(vm))
                    let dropped = (s.captures[vm]?.dropTotal ?? 0) - before
                    s.counters.captureDrops += dropped
                    Self.noteLoss(&s, run: run, what: "capture", count: dropped, kick: &kick)
                    return .done
                case .alert(let a): item = .alert(record.helper, a)
                case .dropCounters(let counters):
                    item = .drops(
                        Self.updateDrops(&s, vm, run, record.helper, counters, limits, &kick))
                case .caCertificate, .sshStream, .sshSession, .keyQuestion, .keyUse,
                    .modelCallLimit, .modelGatewayCeiling:
                    return .done
                // Never kept or traced here: the gateway sends it to the encrypted store only.
                case .browserCookieSeen: return .done
                }
                let entry = Entry(vm: vm, run: run, item: item)
                guard committer.append(entry) != nil else {
                    // Cannot happen: every append runs under this lock after `hasRoom`.
                    if case .exchange(_, _, let taken?) = item {
                        Self.release(&s, vm, taken.size)
                        CaptureJoin.discard(taken)
                    }
                    s.counters.released += 1
                    Self.noteLoss(&s, run: run, what: "queue", kick: &kick)
                    return .done
                }
                var queued = s.queued[vm, default: Queued()]
                if item.isAlert { queued.alerts += 1 } else { queued.records += 1 }
                s.queued[vm] = queued
                return .done
            }
            if case .full = decision {
                _ = room.wait(until: Date(timeIntervalSinceNow: Self.roomPoll))
                room.unlock()
                continue
            }
            room.unlock()
            if kick { planLossWrite() }
            for line in lines { log(line) }
            if let refused, let handler = refusedHost.withLock({ $0 }) {
                for item in refused.list { handler(refused.run, item.host, item.port, item.plain) }
            }
            return
        }
    }

    /// Counts a record that is not kept because its reader was released or the sink closed,
    /// with one log line per interval. The bytes of its captured exchange are let go.
    private static func notKept(
        _ s: inout State, _ vm: VMID, _ record: GatewayRecord, _ lines: inout [String],
        _ limits: Limits, kick: inout Bool
    ) {
        if case .exchange(let e) = record.message, e.captureKey != 0, record.helper == .proxy,
            let taken = s.captures[vm]?.take(e.captureKey)
        {
            release(&s, vm, taken.size)
            CaptureJoin.discard(taken)
        }
        s.counters.released += 1
        // A record not kept is a `queue` loss of its run, or of no run.
        noteLoss(&s, run: s.bindings[vm], what: "queue", kick: &kick)
        s.releasedSinceLog += 1
        let now = ContinuousClock.now
        if s.lastReleasedLog.map({ now - $0 >= limits.overflowLogInterval }) ?? true {
            lines.append(
                "gateway records: \(s.releasedSinceLog) records not kept after the gateway "
                    + "stopped or the sink closed (latest from \(vm.rawValue))")
            s.releasedSinceLog = 0
            s.lastReleasedLog = now
        }
    }

    // MARK: Queue

    /// The bytes of a taken exchange are written or dropped; the join stops counting them.
    private static func release(_ s: inout State, _ vm: VMID, _ size: Int) {
        guard var join = s.captures[vm] else { return }
        s.captures[vm] = nil
        join.release(size)
        if !join.isEmpty || join.heldBytes > 0 { s.captures[vm] = join }
    }

    /// Keeps the helper's totals and returns the summed rows of the kinds it reported.
    private static func updateDrops(
        _ s: inout State, _ vm: VMID, _ run: RunID, _ helper: GatewayHelper,
        _ counters: [GatewayDropCounter], _ limits: Limits, _ kick: inout Bool
    ) -> [GatewayDropCounter] {
        var totals = s.dropTotals[vm, default: [:]]
        var kinds: [String] = []
        for counter in counters {
            let key = DropKey(helper: helper, kind: counter.kind)
            if totals[key] == nil && totals.count >= limits.maxDropKindsPerVM {
                s.counters.dropKindOverflow += 1
                noteLoss(&s, run: run, what: "drop-kinds", kick: &kick)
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

    // MARK: Writes

    private struct Outcome: Sendable {
        var written = 0
        var failed = 0
        var blobsMissing = 0
        var firstError: String?
        /// Rows not written and blobs not stored, by run.
        var failedByRun: [RunID: Int] = [:]
        var missingByRun: [RunID: Int] = [:]
    }

    /// Stores the parts of a captured exchange and the text of an event as blobs of the run,
    /// inside the batch's transaction, and returns their hashes by the name the
    /// event's `blobs` gives them. A blob that cannot be written throws, so the batch fails as a
    /// whole and the log health hears of it.
    private static func storeBlobs(
        of entry: Entry, in db: GRDB.Database, blobs: BlobRefs?, created: CreatedBlobs
    ) throws -> (shas: [String: String], missing: Int) {
        var wanted: [(name: String, data: Data)] = []
        // A captured part is in its spool file, never in memory whole.
        var spooled: [(name: String, spool: BlobSpool.Finished)] = []
        switch entry.item {
        case .exchange(_, _, let taken?):
            for part in CaptureJoin.Part.allCases {
                if let joined = taken.parts[part] { spooled.append((part.blobName, joined.spool)) }
            }
        case .event(_, let e) where !e.text.isEmpty:
            wanted.append(("text", Data(e.text.utf8)))
        default:
            break
        }
        guard let blobs else { return ([:], wanted.count + spooled.count) }
        var shas: [String: String] = [:]
        for (name, data) in wanted {
            shas[name] = try blobs.store(data, for: entry.run, in: db) { created.add($0) }
        }
        var missing = 0
        for (name, spool) in spooled {
            // A part whose spool write failed is a `blob` loss of its run; the
            // exchange is stored without it and the batch goes on.
            if spool.failure != nil {
                missing += 1
                continue
            }
            shas[name] = try blobs.store(spool: spool, for: entry.run, in: db) { created.add($0) }
        }
        return (shas, missing)
    }

    /// An error of the storage itself, not of one row's data: the transaction must fail,
    /// so the log health hears of it.
    static func isStorageFault(_ error: Error) -> Bool {
        StorageFault.isFault(error)
    }

    /// Writes one batch of the committer in one transaction, then frees its places in the
    /// queues and wakes the waiting readers.
    private func commit(_ batch: [Entry]) async {
        guard !batch.isEmpty else { return }
        if let beforeCommit { await beforeCommit() }
        do {
            let chunk = batch
            let blobs = self.blobs
            let created = CreatedBlobs()
            let outcome: Outcome
            do {
                // The blobs of the batch are written with plain flushes in this
                // transaction, before the rows that name them; its commit with `fullfsync` is
                // the one full flush of the batch.
                outcome = try await database.write { db in
                    var outcome = Outcome()
                    for entry in chunk {
                        let stored = try Self.storeBlobs(
                            of: entry, in: db, blobs: blobs, created: created)
                        outcome.blobsMissing += stored.missing
                        if stored.missing > 0 {
                            outcome.missingByRun[entry.run, default: 0] += stored.missing
                        }
                        do {
                            try db.writeGatewayEntry(entry.run, entry.item, blobs: stored.shas)
                            outcome.written += 1
                        } catch {
                            if Self.isStorageFault(error) { throw error }
                            outcome.failed += 1
                            outcome.failedByRun[entry.run, default: 0] += 1
                            if outcome.firstError == nil { outcome.firstError = "\(error)" }
                        }
                    }
                    return outcome
                }
            } catch {
                var failed = Outcome(written: 0, failed: chunk.count, firstError: "\(error)")
                for entry in chunk { failed.failedByRun[entry.run, default: 0] += 1 }
                outcome = failed
                // A failed transaction, a failed blob or a storage error of a row is a failure
                // of the log. A single row refused for its data is not, so a helper's record
                // cannot pause every run.
                onCommitFailure("\(error)")
                // The rolled-back batch leaves the blob files it made with no reference.
                if let blobs, !created.all.isEmpty {
                    do {
                        try await blobs.removeUnreferenced(created.all)
                    } catch {
                        log("gateway records: blobs of a failed batch not removed: \(error)")
                    }
                }
            }
            let blobFailures = outcome.blobsMissing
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
            let kick = state.withLock { s in
                s.counters.writtenRows += outcome.written
                s.counters.failedRows += outcome.failed
                s.counters.blobFailures += blobFailures
                // The rows and blobs this batch lost become `loss` events of their runs.
                var kick = false
                for (run, count) in outcome.failedByRun {
                    Self.noteLoss(&s, run: run, what: "row", count: count, kick: &kick)
                }
                for (run, count) in outcome.missingByRun {
                    Self.noteLoss(&s, run: run, what: "blob", count: count, kick: &kick)
                }
                for entry in chunk {
                    if case .exchange(_, _, let taken?) = entry.item {
                        Self.release(&s, entry.vm, taken.size)
                        // Stored or not, the spool files of the batch are no longer needed.
                        CaptureJoin.discard(taken)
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
                return kick
            }
            if kick { planLossWrite() }
        }
        wakeReaders()
    }

    // MARK: Losses

    /// How many failed writes of the losses plan another try before they wait for the next loss.
    static let maxLossRetries = 5

    /// An event of `run` written outside the sink could not be written. It becomes a loss
    /// `event` of the run, written like the sink's own losses (or in the install log when the
    /// run is gone), with `detail` as the end of its reason.
    public func noteEventLoss(run: RunID, detail: String) {
        let kick = state.withLock { s -> Bool in
            var kick = false
            Self.noteLoss(&s, run: run, what: "event", detail: detail, kick: &kick)
            return kick
        }
        if kick { planLossWrite() }
    }

    /// Writes the pending losses one batch time from now, so a loss is written in the write
    /// after the one that raised it, also when no other record comes.
    private func planLossWrite() {
        let delay = limits.commitCeiling
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.writeLosses()
        }
    }

    /// Writes every pending loss in one transaction: a `loss` event in its run, or a `loss`
    /// entry of `install_log` for a loss with no run. Each pending loss is one row, whatever its
    /// count, so a flood of lost records costs one row per run and `what` per write.
    ///
    /// A loss whose row is refused for its data (its run was deleted, say) is logged and let
    /// go, so it cannot fail every later write. A failed transaction keeps the losses for the
    /// next write and is a failure of the log.
    func writeLosses() async {
        let pending = state.withLock { s in
            s.lossWriteDue = false
            defer { s.losses = [:] }
            return s.losses
        }
        guard !pending.isEmpty else { return }
        let installLoss = self.installLoss
        let dropped = Mutex<[String]>([])
        do {
            try await database.write { db in
                for key in pending.keys.sorted(by: Self.lossOrder) {
                    guard let span = pending[key] else { continue }
                    do {
                        if let run = key.run {
                            do {
                                try db.appendEvent(Self.lossEvent(run, key.what, span))
                            } catch  where !Self.isStorageFault(error) {
                                // A refused event (its run was deleted, say) goes
                                // to the install log with the run's id, so it is not silent.
                                try installLoss(db, run, key.what, span)
                            }
                        } else {
                            try installLoss(db, nil, key.what, span)
                        }
                    } catch {
                        if Self.isStorageFault(error) { throw error }
                        dropped.withLock { $0.append("\(key.what): \(error)") }
                    }
                }
            }
        } catch {
            state.withLock { s in
                for (key, span) in pending {
                    if var newer = s.losses[key] {
                        newer.merge(span)
                        s.losses[key] = newer
                    } else {
                        s.losses[key] = span
                    }
                }
            }
            // The counts reach the daemon log even when the write cannot.
            let counts = pending.keys.sorted(by: Self.lossOrder).map { key in
                "\(key.run?.rawValue ?? "no run") \(key.what) \(pending[key]?.count ?? 0)"
            }
            log(
                "gateway records: loss events not written (kept for the next write: "
                    + counts.joined(separator: ", ") + "): \(error)")
            onCommitFailure("\(error)")
            // The kept losses are tried again, a bounded number of times, also when no
            // gateway traffic follows.
            let again = state.withLock { s -> Bool in
                s.lossRetries += 1
                guard s.lossRetries <= Self.maxLossRetries, !s.lossWriteDue else { return false }
                s.lossWriteDue = true
                return true
            }
            if again { planLossWrite() }
            return
        }
        state.withLock { $0.lossRetries = 0 }
        for line in dropped.withLock({ $0 }) {
            log("gateway records: a loss event was refused: \(line)")
        }
    }

    /// Runs first, then the losses with no run; by `what` within each.
    private static func lossOrder(_ a: LossKey, _ b: LossKey) -> Bool {
        (a.run?.rawValue ?? "~", a.what) < (b.run?.rawValue ?? "~", b.what)
    }

    /// The `loss` event of `span` in `run`.
    static func lossEvent(_ run: RunID, _ what: String, _ span: LossSpan) -> Event {
        Event(
            runId: run, id: 0, ts: span.fromTs, endTs: span.toTs, kind: .loss,
            source: .hostGateway, trust: .host,
            summary: Event.truncatedSummary("Records lost: \(span.count) \(what)"),
            status: .error,
            attrs: LossEvent.attrs(
                what: what, count: span.count, fromTs: span.fromTs, toTs: span.toTs,
                reason: lossReason(what, detail: span.detail)))
    }

    /// The real writer of a loss with no run: one `loss` entry of `install_log`.
    static let installLogLoss: InstallLossWriter = { db, run, what, span in
        try InstallLog.append(
            kind: .loss, runId: run?.rawValue,
            body: .object([
                "what": .string(what), "count": .number(Double(span.count)),
                "fromTs": .number(Double(span.fromTs)), "toTs": .number(Double(span.toTs)),
                "reason": .string(lossReason(what, detail: span.detail)),
            ]),
            ts: span.toTs, in: db)
    }
}

// MARK: Crash losses

extension RecordSink {
    /// The reason of a crash's `batch` loss.
    public static let crashLossReason = "the daemon ended without a clean stop"
}

extension GRDB.Database {
    /// Gives run `run`, which a crash left live, its one `loss` event with `what` = `batch` and
    /// `count` = 1, from the run's last stored event to `now`. Called inside the
    /// recovery's move to Interrupted, so both happen or neither. Writes nothing
    /// and returns false for a run that is not live or already has its `batch` loss.
    ///
    /// "left live" is a run whose row says `starting`, `running` or `paused`; a
    /// `queued` run never had a gateway, so no batch of it can be lost. A run with no stored
    /// event takes its start time, or `now`, as `fromTs`.
    @discardableResult
    public func appendCrashLoss(_ run: RunID, now: EpochMicroseconds) throws -> Bool {
        guard
            let row = try Row.fetchOne(
                self,
                sql: """
                    SELECT r.startedAt AS startedAt,
                        (SELECT MAX(e.ts) FROM events e WHERE e.runId = r.id) AS lastTs
                    FROM runs r
                    WHERE r.id = ? AND r.state IN ('starting', 'running', 'paused')
                    AND NOT EXISTS (
                        SELECT 1 FROM events l WHERE l.runId = r.id AND l.kind = 'loss'
                        AND json_extract(l.attrs, '$.what') = 'batch')
                    """, arguments: [run.rawValue])
        else { return false }
        let lastTs: Int64? = row["lastTs"]
        let startedAt: Int64? = row["startedAt"]
        let from = min(max(lastTs ?? startedAt ?? now, 0), now)
        try appendEvent(
            Event(
                runId: run, id: 0, ts: from, endTs: now, kind: .loss,
                source: .hostGateway, trust: .host,
                summary: "Records lost: 1 batch (the daemon stopped)", status: .error,
                attrs: LossEvent.attrs(
                    what: "batch", count: 1, fromTs: from, toTs: now,
                    reason: RecordSink.crashLossReason)))
        return true
    }
}

/// The hashes of the blob files one batch made.
private final class CreatedBlobs: Sendable {
    private let list = Mutex<[String]>([])
    func add(_ hash: String) { list.withLock { $0.append(hash) } }
    var all: [String] { list.withLock { $0 } }
}

/// Lets a record reader that waits in the sink go. A gateway owns one, binds it to
/// its reader threads and releases it when it stops; `RecordSink.receive` reads it from the
/// calling thread. Once released, a slow or failed log no longer holds the reader, but a full
/// queue still does, so the helpers' last records are kept. Once expired (the gateway's
/// drain limit passed), a record that finds its queue full is counted as `released` instead.
public final class RecordRelease: Sendable {
    @TaskLocal public static var current: RecordRelease?

    private let released = Atomic<Bool>(false)
    private let expired = Atomic<Bool>(false)

    public init() {}

    /// The gateway stops: the log's state no longer holds the reader.
    public func release() { released.store(true, ordering: .releasing) }

    /// The drain limit passed: a full queue no longer holds the reader either. Implies
    /// `release`.
    public func expire() {
        released.store(true, ordering: .releasing)
        expired.store(true, ordering: .releasing)
    }

    public var isReleased: Bool { released.load(ordering: .acquiring) }

    public var isExpired: Bool { expired.load(ordering: .acquiring) }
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
    /// captured bodies when there are any; `timings` and `tls` stay empty.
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
        // A request shows when it ends; a repeated record adds no second event.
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
        // A part that is cut, or whose size or digest did not match, is stored as it
        // came and gets a `loss` event, so the loss is never silent. Also for a repeated
        // exchange record that brings such a part.
        if let taken, !taken.losses.isEmpty {
            let end = Self.exchangeEvent(run, helper, e).endTs ?? e.ts
            for (_, loss) in taken.losses {
                try appendEvent(
                    Event(
                        runId: run, id: 0, ts: e.ts, endTs: end, kind: .loss,
                        source: .hostGateway, trust: .host,
                        summary: Event.truncatedSummary("Capture lost: \(loss.rawValue)"),
                        status: .error,
                        attrs: LossEvent.attrs(
                            what: "capture", count: 1, fromTs: e.ts, toTs: max(end, e.ts),
                            reason: loss.rawValue)))
            }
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

    /// An `event` record of `av-proxy`. The
    /// wire decoder has checked every field. The event is inserted once and never updated
    /// A text is a blob named `text`; its first 8 KiB go to the full-text table.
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
        // The sink's own keys win over the sender's. The MCP groups come only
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

    /// How a gateway alert is stored. It is an `events` row of kind `alert`,
    /// source `host.gateway`, trust `host` (the helper is a host process) and status
    /// `blocked`, with the alert's fields in `attrs`. `appendEvent` gives it the next id of the
    /// run in this write transaction. `prevHash` and `hash` stay empty until the chain is built.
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

    // MARK: Events
    //
    // The text of a helper (host, path, reason) is guest-controlled. It goes into a summary cut
    // to 200 scalars and into `attrs` as JSON strings, and from there into bound parameters
    // only. The id is 0 here; `appendEvent` gives the real one.

    /// The event of an exchange. `net` with status `ok`, or `error` when the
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
    /// `pathCut`, `hostCut` or `reasonCut` member set to true.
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

    /// The event of a connection record, or nil when its exchanges tell the
    /// story. A `dns` event for a DNS flow. A `blocked` event only for a flow the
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
