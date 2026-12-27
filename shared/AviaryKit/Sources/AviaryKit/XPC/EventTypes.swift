import Foundation

// The Events group. The app reads a run's events
// with one pulled call, `events`, and the counts of the Network coverage strip with
// `networkCoverage`. Event ids only rise within a run, so `afterId` is a safe cursor.

/// `events(request)`: one page of a run's events, oldest first.
public struct EventsRequest: Codable, Sendable, Equatable {
    public static let defaultLimit = 500
    /// The most events one reply carries.
    public static let maxLimit = 500
    /// The most events `tail` may ask for (the first load is 2,000).
    public static let maxTail = 2000
    /// The most ids `refreshIds` may hold.
    public static let maxRefreshIds = 200

    public var runId: String
    /// Return events with an id above this one. 0 for the start of the run.
    public var afterId: Int
    /// 1 to `maxLimit`.
    public var limit: Int
    /// Only these kinds; nil for every kind.
    public var kinds: [EventKind]?
    /// The newest N events, 1 to `maxTail`, for the first load. When set, `afterId` is ignored
    /// and the reply holds the newest N in ascending order.
    public var tail: Int?
    /// Ids of events the client still shows as `running`; the reply carries their current
    /// rows in `refreshed`. At most `maxRefreshIds`, without duplicates.
    public var refreshIds: [Int]

    public init(
        runId: String, afterId: Int = 0, limit: Int = EventsRequest.defaultLimit,
        kinds: [EventKind]? = nil, tail: Int? = nil, refreshIds: [Int] = []
    ) {
        self.runId = runId
        self.afterId = afterId
        self.limit = limit
        self.kinds = kinds
        self.tail = tail
        self.refreshIds = refreshIds
    }

    /// The first rule the request breaks, as an `invalidState` error; nil when it is sound.
    /// The daemon applies this to every request it receives (T3 adds the check of `runId`).
    public var violation: AviaryError? {
        if !(1...Self.maxLimit).contains(limit) {
            return AviaryError(
                .invalidState, message: "limit must be from 1 to \(Self.maxLimit).")
        }
        if afterId < 0 {
            return AviaryError(.invalidState, message: "afterId must not be negative.")
        }
        if let tail, !(1...Self.maxTail).contains(tail) {
            return AviaryError(.invalidState, message: "tail must be from 1 to \(Self.maxTail).")
        }
        if refreshIds.count > Self.maxRefreshIds {
            return AviaryError(
                .invalidState,
                message: "refreshIds may hold at most \(Self.maxRefreshIds) ids.")
        }
        if refreshIds.contains(where: { $0 < 0 }) || Set(refreshIds).count != refreshIds.count {
            return AviaryError(
                .invalidState, message: "refreshIds must be unique and not negative.")
        }
        return nil
    }
}

/// The reply of `events`.
public struct EventsPage: Codable, Sendable, Equatable {
    /// New events, ascending by id, at most `EventsRequest.limit`.
    public var events: [Event]
    /// The current rows of the events named in `refreshIds`.
    public var refreshed: [Event]
    /// The highest id in `events`; the request's `afterId` when `events` is empty. Pass it as
    /// the next `afterId`.
    public var lastId: Int
    /// More events wait beyond `lastId`; ask again at once.
    public var hasMore: Bool
    /// The run's state, so the client knows when to stop polling.
    public var state: RunState

    public init(
        events: [Event], refreshed: [Event] = [], lastId: Int, hasMore: Bool, state: RunState
    ) {
        self.events = events
        self.refreshed = refreshed
        self.lastId = lastId
        self.hasMore = hasMore
        self.state = state
    }
}

/// `eventBlob(request)`: one blob that an event names (protocol 4). The names
/// are the keys of the event's `blobs`: `text`, `requestHeaders`, `requestBody`,
/// `responseHeaders` and `responseBody`.
public struct EventBlobRequest: Codable, Sendable, Equatable {
    /// The most bytes one reply carries.
    public static let maxBytes = 4 << 20
    /// The longest blob name.
    public static let maxNameLength = 32

    public var runId: String
    public var eventId: Int
    /// 1 to `maxNameLength` characters of `A-Z` and `a-z`.
    public var name: String

    public init(runId: String, eventId: Int, name: String) {
        self.runId = runId
        self.eventId = eventId
        self.name = name
    }

    /// True when `name` has the form of a blob name.
    public static func isValidName(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && bytes.count <= maxNameLength
            && bytes.allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }
    }

    /// The first rule the request breaks, as an `invalidState` error; nil when it is sound.
    public var violation: AviaryError? {
        if eventId < 1 {
            return AviaryError(.invalidState, message: "eventId must be 1 or more.")
        }
        if !Self.isValidName(name) {
            return AviaryError(
                .invalidState,
                message: "name must be 1 to \(Self.maxNameLength) letters from A to Z.")
        }
        return nil
    }
}

/// The reply of `eventBlob`.
public struct EventBlobReply: Codable, Sendable, Equatable {
    /// The first `EventBlobRequest.maxBytes` bytes of the blob at most.
    public var data: Data
    /// The blob is longer than `data`.
    public var cut: Bool

    public init(data: Data, cut: Bool) {
        self.data = data
        self.cut = cut
    }
}

/// `networkCoverage(runId)`: the numbers of the coverage strip, counted from the
/// `connections` and `drop_counters` tables.
public struct NetworkCoverage: Codable, Sendable, Equatable {
    /// Every connection record of the run.
    public var connections: Int
    /// Connections whose requests the gateway read.
    public var inspected: Int
    /// Connections seen without reading them.
    public var metadataOnly: Int
    /// Connections or requests that were refused.
    public var blocked: Int
    /// IPv6 packets dropped (`drop_counters`).
    public var droppedIPv6Packets: Int
    /// The real places the run's connections went to, largest first, at most
    /// `NetworkDestination.maxCount`. Nil when the daemon is older and does not say; an empty
    /// list means the run reached no public address.
    public var destinations: [NetworkDestination]?

    public init(
        connections: Int = 0, inspected: Int = 0, metadataOnly: Int = 0, blocked: Int = 0,
        droppedIPv6Packets: Int = 0, destinations: [NetworkDestination]? = nil
    ) {
        self.destinations = destinations
        self.connections = connections
        self.inspected = inspected
        self.metadataOnly = metadataOnly
        self.blocked = blocked
        self.droppedIPv6Packets = droppedIPv6Packets
    }
}

/// One place a run's connections went to: a public address, with the name the guest asked for
/// when there was one. Private, loopback, link-local, unspecified and DNS pool addresses, DNS
/// flows and rows without an address are never listed.
public struct NetworkDestination: Codable, Sendable, Equatable {
    /// The most destinations one reply carries.
    public static let maxCount = 500

    public var address: String
    public var name: String?
    /// Connections to this destination, blocked ones included.
    public var connections: Int
    /// Bytes sent plus bytes received.
    public var bytes: Int
    /// Connections the gateway refused or blocked.
    public var blocked: Int

    public init(address: String, name: String? = nil, connections: Int, bytes: Int, blocked: Int) {
        self.address = address
        self.name = name
        self.connections = connections
        self.bytes = bytes
        self.blocked = blocked
    }
}

/// The notice that the Mac's copy of a run's folders changed after the run started. The daemon sends it as a `system` event of the run, on the event stream the
/// app already reads with `events`; `attrs` holds the notice under the note `mac-copy-changed`.
/// Protocol 16. It names at most `maxPaths` paths, each relative to its folder; `count` is the
/// number of files that differ, which may be more.
public struct MacCopyChange: Codable, Sendable, Equatable {
    /// The `note` of the event's `attrs`.
    public static let note = "mac-copy-changed"
    /// The most paths one notice names.
    public static let maxPaths = 20
    /// The highest count a notice may carry. Ten times the scan limit of a
    /// folder (200,000 entries) for the project folder and its further folders.
    public static let maxCount = 2_000_000
    /// The longest folder or relative path, in bytes.
    public static let maxPathBytes = 1024
    /// The most paths changed on both sides one notice names.
    public static let maxConflicts = 50

    /// One changed file.
    public struct Path: Codable, Sendable, Equatable {
        /// The Mac folder the file is in: the project folder or a further folder, absolute.
        public var folder: String
        /// The file's path relative to `folder`, with `/` between its parts.
        public var path: String

        public init(folder: String, path: String) {
            self.folder = folder
            self.path = path
        }

        /// True when the folder is absolute and the path relative, with no empty, `.` or `..`
        /// part, within the length and with no control character.
        public var isValid: Bool {
            guard folder.hasPrefix("/"), folder.utf8.count <= MacCopyChange.maxPathBytes,
                !ProjectSettingLimits.hasControl(folder), !path.isEmpty,
                path.utf8.count <= MacCopyChange.maxPathBytes,
                !ProjectSettingLimits.hasControl(path), !path.hasPrefix("/")
            else { return false }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
    }

    public var runId: String
    /// How many files differ from the run's baseline, at least `paths.count`.
    public var count: Int
    /// At most `maxPaths` of them.
    public var paths: [Path]
    /// How many files the run brought in from the Mac so far. 0 when
    /// the sync is off. Absent in a notice of an older daemon.
    public var synced: Int
    /// The Mac files, absolute, changed on both sides: nothing was written for them. At most
    /// `maxConflicts`.
    public var conflicts: [String]
    /// True when a walk of the folders stopped at its entry limit, so files past it were not
    /// compared or brought in and `count` may be short. Absent in a notice
    /// of an older daemon.
    public var incomplete: Bool

    public init(
        runId: String, count: Int, paths: [Path], synced: Int = 0, conflicts: [String] = [],
        incomplete: Bool = false
    ) {
        self.runId = runId
        self.count = count
        self.paths = paths
        self.synced = synced
        self.conflicts = conflicts
        self.incomplete = incomplete
    }

    private enum CodingKeys: String, CodingKey {
        case runId, count, paths, synced, conflicts, incomplete
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runId = try c.decode(String.self, forKey: .runId)
        count = try c.decode(Int.self, forKey: .count)
        paths = try c.decode([Path].self, forKey: .paths)
        synced = try c.decodeIfPresent(Int.self, forKey: .synced) ?? 0
        conflicts = try c.decodeIfPresent([String].self, forKey: .conflicts) ?? []
        incomplete = try c.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }

    /// True for an absolute path within twice `maxPathBytes`, with no control character.
    public static func isValidConflict(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 2 * maxPathBytes + 1
            && !ProjectSettingLimits.hasControl(path)
    }

    /// A notice for `changed`, cut to its first `maxPaths` paths; `count` is all of them.
    public init(runId: String, changed: [Path]) {
        self.init(
            runId: runId, count: min(changed.count, Self.maxCount),
            paths: Array(changed.prefix(Self.maxPaths)))
    }

    /// The first rule the notice breaks, as an `invalidState` error; nil when it is sound. The
    /// daemon checks before it sends and the client after it decodes.
    public var violation: AviaryError? {
        if RunID(rawValue: runId) == nil {
            return AviaryError(.invalidState, message: "The notice names no valid run.")
        }
        if paths.count > Self.maxPaths {
            return AviaryError(
                .invalidState, message: "A notice may name at most \(Self.maxPaths) paths.")
        }
        if count < paths.count || count > Self.maxCount {
            return AviaryError(.invalidState, message: "The notice's count is out of range.")
        }
        if !paths.allSatisfy(\.isValid) {
            return AviaryError(.invalidState, message: "The notice holds a path that is not valid.")
        }
        if synced < 0 || synced > Self.maxCount {
            return AviaryError(.invalidState, message: "The notice's synced count is out of range.")
        }
        if conflicts.count > Self.maxConflicts {
            return AviaryError(
                .invalidState,
                message:
                    "A notice may name at most \(Self.maxConflicts) files changed on both sides.")
        }
        if !conflicts.allSatisfy(Self.isValidConflict) {
            return AviaryError(.invalidState, message: "The notice holds a path that is not valid.")
        }
        return nil
    }

    /// The event's `attrs`: `note`, `count` and `paths` (objects with `folder` and `path`);
    /// `synced` and `conflicts` only when the sync brought something in or found a conflict, so
    /// a notice without them reads as before.
    public var attrs: RecordJSON {
        var fields: [String: RecordJSON] = [
            "note": .string(Self.note),
            "count": .int(Int64(count)),
            "paths": .array(
                paths.map { .object(["folder": .string($0.folder), "path": .string($0.path)]) }),
        ]
        if synced > 0 { fields["synced"] = .int(Int64(synced)) }
        if !conflicts.isEmpty { fields["conflicts"] = .array(conflicts.map { .string($0) }) }
        if incomplete { fields["incomplete"] = .bool(true) }
        return .object(fields)
    }

    /// The `system` event that carries the notice; the store gives it its id.
    public func event(at ts: EpochMicroseconds) -> Event? {
        guard violation == nil, let id = RunID(rawValue: runId) else { return nil }
        let summary =
            "The Mac's copy changed after this run started: \(count) "
            + (count == 1 ? "file" : "files")
        return Event(
            runId: id, id: 0, ts: ts, kind: .system, source: .hostVM, trust: .host,
            summary: summary, status: .ok, attrs: attrs)
    }

    /// The notice an event carries, or nil when the event is no such notice or breaks a limit.
    /// Only the daemon writes it: an event from another source (`av-proxy` may write system
    /// events and chooses their `note`) or with another trust is never a notice.
    public init?(event: Event) {
        guard event.kind == .system, event.source == .hostVM, event.trust == .host,
            case .object(let attrs)? = event.attrs,
            case .string(Self.note)? = attrs["note"], case .int(let count)? = attrs["count"],
            case .array(let items)? = attrs["paths"], items.count <= Self.maxPaths,
            let count = Int(exactly: count)
        else { return nil }
        var paths: [Path] = []
        for item in items {
            guard case .object(let fields) = item, case .string(let folder)? = fields["folder"],
                case .string(let path)? = fields["path"]
            else { return nil }
            paths.append(Path(folder: folder, path: path))
        }
        var synced = 0
        if let field = attrs["synced"] {
            guard case .int(let value) = field, let number = Int(exactly: value) else { return nil }
            synced = number
        }
        var conflicts: [String] = []
        if let field = attrs["conflicts"] {
            guard case .array(let items) = field, items.count <= Self.maxConflicts else {
                return nil
            }
            for item in items {
                guard case .string(let path) = item else { return nil }
                conflicts.append(path)
            }
        }
        var incomplete = false
        if let field = attrs["incomplete"] {
            guard case .bool(let value) = field else { return nil }
            incomplete = value
        }
        self.init(
            runId: event.runId.rawValue, count: count, paths: paths, synced: synced,
            conflicts: conflicts, incomplete: incomplete)
        if violation != nil { return nil }
    }

    /// The notices of a page of events, oldest first.
    public static func notices(in events: [Event]) -> [MacCopyChange] {
        events.compactMap { MacCopyChange(event: $0) }
    }
}

/// The state of one forwarded port of a run. The daemon
/// sends it as a `system` event of the run, on the event stream the app already reads with
/// `events`, the way it sends `MacCopyChange`; `attrs` holds it under the note
/// `port-forward-state`. Protocol 17. A Mac port that is in use does not stop the run: the
/// port is not forwarded and this event says why.
public struct PortForwardState: Codable, Sendable, Equatable {
    /// The `note` of the event's `attrs`.
    public static let note = "port-forward-state"
    /// The longest reason, in bytes. One short line.
    public static let maxReasonBytes = 200
    /// The lowest Mac port a run may listen on (the daemon's
    /// `PortChecks.lowestMacPort`).
    public static let lowestMacPort = 1024

    /// What became of the Mac port.
    public enum State: String, Codable, Sendable, Equatable, CaseIterable {
        /// The daemon listens on `127.0.0.1` and `::1` at `macPort`.
        case listening
        /// Another process holds `macPort`; the port is not forwarded.
        case inUse
        /// The listener could not be opened for another reason, given in `reason`.
        case failed
        /// The listener was closed: at standby, stop or end.
        case closed
    }

    public var runId: String
    public var macPort: Int
    public var guestPort: Int
    public var state: State
    /// A short plain reason, such as "the port is in use"; empty when there is none.
    public var reason: String

    public init(runId: String, macPort: Int, guestPort: Int, state: State, reason: String = "") {
        self.runId = runId
        self.macPort = macPort
        self.guestPort = guestPort
        self.state = state
        self.reason = reason
    }

    /// The first rule the state breaks, as an `invalidState` error; nil when it is sound. The
    /// daemon checks before it sends and the client after it decodes.
    public var violation: AviaryError? {
        if RunID(rawValue: runId) == nil {
            return AviaryError(.invalidState, message: "The port state names no valid run.")
        }
        if !(Self.lowestMacPort...65535).contains(macPort) {
            return AviaryError(.invalidState, message: "The port state's Mac port is out of range.")
        }
        if !(1...65535).contains(guestPort) {
            return AviaryError(
                .invalidState, message: "The port state's guest port is out of range.")
        }
        if reason.utf8.count > Self.maxReasonBytes || ProjectSettingLimits.hasControl(reason) {
            return AviaryError(.invalidState, message: "The port state's reason is not valid.")
        }
        return nil
    }

    /// The event's `attrs`: `note`, `macPort`, `guestPort`, `state` and `reason`.
    public var attrs: RecordJSON {
        .object([
            "note": .string(Self.note),
            "macPort": .int(Int64(macPort)),
            "guestPort": .int(Int64(guestPort)),
            "state": .string(state.rawValue),
            "reason": .string(reason),
        ])
    }

    /// The `system` event that carries the state; the store gives it its id. `failed` and
    /// `inUse` have the status `error`.
    public func event(at ts: EpochMicroseconds) -> Event? {
        guard violation == nil, let id = RunID(rawValue: runId) else { return nil }
        let summary: String
        switch state {
        case .listening:
            summary = "Mac port \(macPort) forwards to port \(guestPort) in the VM"
        case .inUse:
            summary = "Mac port \(macPort) is in use, so port \(guestPort) is not forwarded"
        case .failed:
            summary =
                "Mac port \(macPort) could not be opened, so port \(guestPort) is not forwarded"
        case .closed:
            summary = "Mac port \(macPort) no longer forwards to port \(guestPort)"
        }
        let failed = state == .inUse || state == .failed
        return Event(
            runId: id, id: 0, ts: ts, kind: .system, source: .hostVM, trust: .host,
            summary: summary, status: failed ? .error : .ok, attrs: attrs)
    }

    /// The state an event carries, or nil when the event is no such state or breaks a limit.
    /// Only the daemon writes it: an event from another source or with another trust is never
    /// a port state (as for `MacCopyChange`).
    public init?(event: Event) {
        guard event.kind == .system, event.source == .hostVM, event.trust == .host,
            case .object(let attrs)? = event.attrs,
            case .string(Self.note)? = attrs["note"],
            case .int(let mac)? = attrs["macPort"], let macPort = Int(exactly: mac),
            case .int(let guest)? = attrs["guestPort"], let guestPort = Int(exactly: guest),
            case .string(let raw)? = attrs["state"], let state = State(rawValue: raw),
            case .string(let reason)? = attrs["reason"]
        else { return nil }
        self.init(
            runId: event.runId.rawValue, macPort: macPort, guestPort: guestPort, state: state,
            reason: reason)
        if violation != nil { return nil }
    }

    /// The states of a page of events, oldest first.
    public static func states(in events: [Event]) -> [PortForwardState] {
        events.compactMap { PortForwardState(event: $0) }
    }

    /// The newest state of each Mac port in a page of events, by Mac port.
    public static func latest(in events: [Event]) -> [Int: PortForwardState] {
        var out: [Int: PortForwardState] = [:]
        for state in states(in: events) { out[state.macPort] = state }
        return out
    }
}

/// The event of an access request: a `system` event whose `attrs.note` is
/// `access-request`, written for each raise, answer, expiry and drop. Like `PortForwardState`
/// it needs no new `EventKind`, so the store and the schemas stay as they are.
public struct AccessRequestEvent: Codable, Sendable, Equatable {
    /// The `note` of the event's `attrs`.
    public static let note = "access-request"

    public enum Step: String, Codable, Sendable, Equatable, CaseIterable {
        case raised, answered, expired, dropped
    }

    public var requestId: String
    public var kind: AccessRequestKind
    public var target: String
    public var source: AccessRequestSource
    public var step: Step
    /// Set only for `answered`.
    public var answer: AccessAnswer?
    /// The policy that denied the request at once (`access.kinds`), such as "the
    /// policy acme (version 3)". Nil for every other event.
    public var policy: String?
    /// Why the request was denied with no answer of the person: `noAnswerer`. Nil for every other event.
    public var reason: String?

    /// The `reason` of a request denied because the run has nobody to ask.
    public static let noAnswerer = "no-answerer"

    public init(
        requestId: String, kind: AccessRequestKind, target: String, source: AccessRequestSource,
        step: Step, answer: AccessAnswer? = nil, policy: String? = nil, reason: String? = nil
    ) {
        self.reason = reason
        self.requestId = requestId
        self.kind = kind
        self.target = target
        self.source = source
        self.step = step
        self.answer = answer
        self.policy = policy
    }

    public var attrs: RecordJSON {
        var fields: [String: RecordJSON] = [
            "note": .string(Self.note),
            "requestId": .string(requestId),
            "kind": .string(kind.rawValue),
            "target": .string(target),
            "source": .string(source.rawValue),
            "step": .string(step.rawValue),
        ]
        if let answer { fields["answer"] = .string(answer.rawValue) }
        if let policy { fields["policy"] = .string(policy) }
        if let reason { fields["reason"] = .string(reason) }
        return .object(fields)
    }

    /// The `system` event; the store gives it its id. Source `host.monitor`.
    public func event(runId: RunID, at ts: EpochMicroseconds) -> Event {
        let summary: String
        switch step {
        case .raised: summary = "Access requested: \(kind.rawValue) \(target)"
        case .answered where policy != nil:
            summary = "Access denied by \(policy ?? ""): \(kind.rawValue) \(target)"
        case .answered where reason == Self.noAnswerer:
            summary = "Access denied, nobody can answer: \(kind.rawValue) \(target)"
        case .answered: summary = "Access \(answer?.rawValue ?? "answered"): \(target)"
        case .expired: summary = "Access request expired: \(target)"
        case .dropped: summary = "Access request dropped: \(target)"
        }
        return Event(
            runId: runId, id: 0, ts: ts, kind: .system, source: .hostMonitor, trust: .host,
            summary: Event.truncatedSummary(summary), status: .ok, attrs: attrs)
    }

    /// The record an event carries, or nil when it is no such event.
    public init?(event: Event) {
        guard event.kind == .system, event.source == .hostMonitor, event.trust == .host,
            case .object(let attrs)? = event.attrs,
            case .string(Self.note)? = attrs["note"],
            case .string(let requestId)? = attrs["requestId"],
            case .string(let rawKind)? = attrs["kind"],
            let kind = AccessRequestKind(rawValue: rawKind),
            case .string(let target)? = attrs["target"],
            case .string(let rawSource)? = attrs["source"],
            let source = AccessRequestSource(rawValue: rawSource),
            case .string(let rawStep)? = attrs["step"], let step = Step(rawValue: rawStep)
        else { return nil }
        var answer: AccessAnswer?
        if case .string(let raw)? = attrs["answer"] { answer = AccessAnswer(rawValue: raw) }
        var policy: String?
        if case .string(let raw)? = attrs["policy"] { policy = raw }
        var reason: String?
        if case .string(let raw)? = attrs["reason"] { reason = raw }
        self.init(
            requestId: requestId, kind: kind, target: target, source: source, step: step,
            answer: answer, policy: policy, reason: reason)
    }
}
