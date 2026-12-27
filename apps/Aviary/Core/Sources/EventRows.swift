import AviaryKit
import Foundation

/// Which glyph a row shows at its right edge.
public enum TrustMark: String, Sendable, Equatable {
    /// Seen by the host itself: no glyph.
    case host
    case guest
    case guestRoot
    case agent
    /// Sent by the agent, seen by the host.
    case agentSeenByHost
}

/// One line of the expanded row: a key and its value, both as plain text.
public struct DetailRow: Identifiable, Equatable, Sendable {
    public var id: String { key }
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// The texts of one Timeline row.
public struct TimelineRowText: Identifiable, Equatable, Sendable {
    public let id: Int
    /// `HH:mm:ss`.
    public let time: String
    /// The word of the `TimelineType` that gives the badge its colours, such as `NET`.
    public let badgeType: String
    /// The word on the badge, such as `DNS`.
    public let badgeWord: String
    public let summary: String
    public let isError: Bool
    public let isRunning: Bool
    public let trust: TrustMark
    public let kind: EventKind
    /// The turn of an agent step, from the contract's `turn` key.
    public let turn: Int?
    /// A step of a side call (contract section 5).
    public let isSide: Bool
    /// A step of the agent (`user`, `assistant`, `tool`, `system`), as opposed to a host row.
    public let isAgentStep: Bool
    /// A tool row sits under the answer that made the call.
    public let isIndented: Bool
    /// A note of the agent itself: its badge is drawn quietly.
    public let isQuiet: Bool
    /// When the step began and ended, in microseconds. For a joined tool row the end is the
    /// result's time; for any other row it is the event's own end, or its start.
    public let startMicros: EpochMicroseconds
    public let endMicros: EpochMicroseconds
    /// "1.2 s" for a tool call that has ended; nil for any other row.
    public let durationText: String?
    let event: Event
    /// For a tool call, the result that came back with the same `toolUseId`.
    let partner: Event?
    let timeZone: TimeZone

    /// The key and value lines of the expanded row. Built when asked for, not for every row.
    public var details: [DetailRow] { EventRows.details(event, timeZone: timeZone) }
}

/// The texts of one Network row. Every field is plain text; an absent field is empty.
public struct NetworkRowText: Identifiable, Equatable, Sendable {
    public let id: Int
    public let time: String
    public let proto: String
    public let visibility: String
    public let method: String
    public let host: String
    public let path: String
    public let status: String
    public let sent: String
    public let received: String
    public let duration: String
    public let rule: String
    public let reason: String
    public let isBlocked: Bool
    public let isMetadataOnly: Bool
    public let isInspected: Bool
    public let isError: Bool
    /// When the request began, in microseconds.
    public let startMicros: EpochMicroseconds
    /// The country of the address the run connected to, when the table names one.
    public let country: String?
    /// The place the map puts the address in: a country code or a city's id.
    public let place: String?
    let event: Event
    let timeZone: TimeZone

    /// The fields shown below the table for a selected row. Built when asked for.
    public var details: [DetailRow] { EventRows.details(event, timeZone: timeZone) }
}

/// Pure functions from an `Event` to the texts of its rows. Text that came from the guest (host,
/// path, reason) is shown as plain text only: control, invisible and bidirectional
/// characters are replaced by a visible `<U+XXXX>` mark, and long text is cut.
public enum EventRows {
    /// Display limits. The summary limit is the event type's own (200); the
    /// others are generous for one table cell.
    public static let summaryLimit = Event.maxSummaryScalars
    public static let hostLimit = 255
    public static let pathLimit = 512
    public static let reasonLimit = 200
    public static let valueLimit = 1000

    // MARK: Text safety

    /// Replaces control, format (zero width and bidirectional), separator, private-use and
    /// surrogate scalars by `<U+XXXX>`, then cuts to `limit` scalars with an ellipsis.
    public static func safe(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        for scalar in text.unicodeScalars {
            if count >= limit {
                out.append("\u{2026}")
                break
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse,
                .surrogate, .unassigned:
                out.append(contentsOf: String(format: "<U+%04X>", scalar.value).unicodeScalars)
            default:
                out.append(scalar)
            }
            count += 1
        }
        return String(out)
    }

    // MARK: Time

    /// `HH:mm:ss` in `timeZone`.
    public static func time(_ micros: EpochMicroseconds, timeZone: TimeZone = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        let local =
            Int((Double(micros) / 1_000_000).rounded(.down)) + timeZone.secondsFromGMT(for: date)
        let day = ((local % 86_400) + 86_400) % 86_400
        return String(format: "%02d:%02d:%02d", day / 3600, (day % 3600) / 60, day % 60)
    }

    // MARK: Badge and trust

    /// The badge of a kind: the `TimelineType` word for the colours, and the word shown.
    public static func badge(for kind: EventKind) -> (type: String, word: String) {
        switch kind {
        case .system: ("SYSTEM", "SYSTEM")
        case .user: ("USER", "USER")
        case .context: ("CONTEXT", "CONTEXT")
        case .assistant: ("ASSISTANT", "ASSISTANT")
        case .tool: ("TOOL", "TOOL")
        case .process: ("PROCESS", "PROCESS")
        case .file: ("FILE", "FILE")
        case .net: ("NET", "NET")
        case .dns: ("NET", "DNS")
        case .blocked: ("BLOCKED", "BLOCKED")
        case .checkpoint: ("APPLY", "CHECKPOINT")
        case .apply: ("APPLY", "APPLY")
        case .gap: ("GAP", "GAP")
        case .alert: ("ALERT", "ALERT")
        case .lifecycle: ("APPLY", "RUN")
        // A step of a suggestion.
        case .advisor: ("ADVISOR", "ADVISOR")
        // The agent browser.
        case .browser: ("BROWSER", "BROWSER")
        // Records that were not stored: the GAP colours.
        case .loss: ("GAP", "LOSS")
        }
    }

    /// A request-derived event (source `host.gateway`, trust `agent`) was sent by
    /// the agent and seen by the host.
    public static func trustMark(_ event: Event) -> TrustMark {
        switch event.trust {
        case .host: .host
        case .guest: .guest
        case .guestRoot: .guestRoot
        case .agent: event.source == .hostGateway ? .agentSeenByHost : .agent
        }
    }

    public static func isError(_ event: Event) -> Bool {
        event.status == .error || event.status == .blocked || event.kind == .blocked
    }

    // MARK: Lenient attribute reading

    private static func attr(_ event: Event, _ keys: [String]) -> RecordJSON? {
        guard case .object(let object)? = event.attrs else { return nil }
        for key in keys {
            if let value = object[key], value != .null { return value }
        }
        return nil
    }

    private static func text(_ value: RecordJSON?) -> String {
        switch value {
        case .string(let s)?: s
        case .int(let n)?: String(n)
        case .double(let d)?: d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
        case .bool(let b)?: b ? "true" : "false"
        default: ""
        }
    }

    private static func integer(_ value: RecordJSON?) -> Int64? {
        switch value {
        case .int(let n)?: n
        case .double(let d)?: d.isFinite ? Int64(d) : nil
        case .string(let s)?: Int64(s)
        default: nil
        }
    }

    private static func bytes(_ value: RecordJSON?) -> String {
        guard let n = integer(value) else { return "" }
        return Formatting.byteSize(n)
    }

    /// "12 ms" below one second, "1.2 s" below one minute, then as every other duration.
    public static func durationText(milliseconds: Int64) -> String {
        if milliseconds < 1000 { return "\(max(0, milliseconds)) ms" }
        if milliseconds < 60_000 { return String(format: "%.1f s", Double(milliseconds) / 1000) }
        return Formatting.duration(Double(milliseconds) / 1000)
    }

    // MARK: Rows

    /// The kinds an adapter writes as steps of the agent.
    public static let agentKinds: Set<EventKind> = [.user, .assistant, .tool, .context, .system]
    /// The kinds the host writes about the run's traffic.
    public static let networkKinds: Set<EventKind> = [.net, .dns, .blocked]
    /// A joined tool row shows the call, an arrow and the start of the result.
    public static let toolArrow = " \u{2192} "
    /// The length of a joined tool row's summary (call and result together).
    public static let toolSummaryLimit = 320

    /// Whether a `tool` event is the result half of a call (contract section 5).
    public static func isToolResult(_ event: Event) -> Bool {
        event.kind == .tool
            && SessionUse.attr(event, TraceKeys.phase) == .string(TraceKeys.phaseResult)
    }

    /// The whole number of an attribute, when it is one.
    public static func intAttr(_ event: Event, _ key: String) -> Int? {
        integer(attr(event, [key])).map { Int(clamping: $0) }
    }

    /// The text of an attribute, when it has one.
    public static func textAttr(_ event: Event, _ key: String) -> String? {
        let value = text(attr(event, [key]))
        return value.isEmpty ? nil : value
    }

    /// - Parameters:
    ///   - partner: for a tool call, the result with the same `toolUseId`, when it has come.
    ///   - runActive: a call with no result is shown as running only while the run is active.
    public static func timelineRow(
        _ event: Event, partner: Event? = nil, runActive: Bool = true,
        timeZone: TimeZone = .current
    ) -> TimelineRowText {
        let badge = badge(for: event.kind)
        let isCall = event.kind == .tool && !isToolResult(event)
        let words = isCall ? ToolCallText.words(event.summary) : event.summary
        var summary = safe(words, limit: summaryLimit)
        var failed = isError(event)
        var running = event.status == .running
        if isCall, event.toolUseId != nil {
            if let partner {
                summary = safe(
                    words + toolArrow + partner.summary, limit: toolSummaryLimit)
                failed = failed || isError(partner)
                running = false
            } else {
                running = runActive
            }
        }
        return TimelineRowText(
            id: event.id, time: time(event.ts, timeZone: timeZone), badgeType: badge.type,
            badgeWord: badge.word, summary: summary,
            isError: failed, isRunning: running,
            trust: trustMark(event), kind: event.kind, turn: intAttr(event, TraceKeys.turn),
            isSide: SessionUse.isSide(event), isAgentStep: agentKinds.contains(event.kind),
            isIndented: event.kind == .tool, isQuiet: event.kind == .system,
            startMicros: event.ts, endMicros: endMicros(event, partner),
            durationText: toolDuration(event, partner), event: event, partner: partner,
            timeZone: timeZone)
    }

    /// The end of a row: the result's time for a joined tool call, else the event's own end.
    static func endMicros(_ event: Event, _ partner: Event?) -> EpochMicroseconds {
        max(event.ts, partner?.ts ?? event.endTs ?? event.ts)
    }

    /// How long a finished tool call took: the length the adapter wrote (`durationMs`, on the
    /// result or the call), else the time from the call to its result or its own end.
    static func toolDuration(_ event: Event, _ partner: Event?) -> String? {
        guard event.kind == .tool, !isToolResult(event) else { return nil }
        let wrote =
            partner.flatMap { intAttr($0, TraceKeys.durationMs) }
            ?? intAttr(event, TraceKeys.durationMs)
        if let wrote, wrote >= 0 { return durationText(milliseconds: Int64(wrote)) }
        guard partner != nil || event.endTs != nil else { return nil }
        let micros = endMicros(event, partner) - event.ts
        return micros > 0 ? durationText(milliseconds: micros / 1000) : nil
    }

    /// The one rule for "blocked" (the Blocked chip and the coverage strip of the daemon): the
    /// policy refused the request or the connection. A flow that failed for another reason
    /// (a reset or a timeout) is a `net` event with status `error`, and is not blocked.
    public static func isBlocked(_ event: Event) -> Bool {
        event.kind == .blocked || event.status == .blocked
    }

    public static func networkRow(
        _ event: Event, timeZone: TimeZone = .current, geo: GeoData? = nil
    ) -> NetworkRowText {
        let blocked = isBlocked(event)
        let resolved = geo.flatMap { NetworkMapModel.place(of: event, in: $0) }
        let visibilityRaw = text(attr(event, ["visibility"])).lowercased()
        let method = text(attr(event, ["method"]))
        let metadataOnly = visibilityRaw.contains("metadata")
        // A blocked request can have been read, so it still counts as inspected.
        let inspected =
            !metadataOnly
            && (visibilityRaw.contains("inspect") || visibilityRaw.contains("full")
                || !method.isEmpty)
        var proto = text(attr(event, ["protocol", "proto"]))
        if proto.isEmpty && event.kind == .dns { proto = "DNS" }
        let visibility: String =
            metadataOnly
            ? "Metadata only"
            : inspected
                ? "Inspected"
                : safe(text(attr(event, ["visibility"])), limit: 40)
        var duration = ""
        if let ms = integer(attr(event, ["durationMs", "duration_ms", "duration"])) {
            duration = durationText(milliseconds: ms)
        } else if let end = event.endTs, end >= event.ts {
            duration = durationText(milliseconds: (end - event.ts) / 1000)
        }
        let status = text(attr(event, ["status", "statusCode", "status_code"]))
        let statusNumber = Int(status) ?? 0
        return NetworkRowText(
            id: event.id, time: time(event.ts, timeZone: timeZone),
            proto: safe(proto, limit: 16), visibility: visibility,
            method: safe(method, limit: 16),
            host: safe(text(attr(event, ["host"])), limit: hostLimit),
            path: safe(text(attr(event, ["path"])), limit: pathLimit),
            status: safe(status, limit: 24),
            sent: bytes(attr(event, ["bytesUp", "bytes_up", "sent"])),
            received: bytes(attr(event, ["bytesDown", "bytes_down", "received"])),
            duration: duration, rule: safe(text(attr(event, ["ruleId", "rule"])), limit: 80),
            reason: safe(
                NetworkReasonText.words(
                    text(attr(event, ["reason"])),
                    name: { geo?.map.places[$0]?.name }),
                limit: reasonLimit),
            isBlocked: blocked, isMetadataOnly: metadataOnly, isInspected: inspected,
            isError: blocked || event.status == .error || statusNumber >= 400,
            startMicros: event.ts, country: resolved?.countryCode, place: resolved?.id,
            event: event, timeZone: timeZone)
    }

    /// The key and value lines of an expanded row: the event's own fields, then its attributes
    /// sorted by key.
    public static func details(_ event: Event, timeZone: TimeZone = .current) -> [DetailRow] {
        var rows = [
            DetailRow(key: "id", value: String(event.id)),
            DetailRow(key: "time", value: time(event.ts, timeZone: timeZone)),
            DetailRow(key: "kind", value: event.kind.rawValue),
            DetailRow(key: "source", value: event.source.rawValue),
            DetailRow(key: "trust", value: event.trust.rawValue),
            DetailRow(key: "status", value: event.status.rawValue),
        ]
        if case .object(let object)? = event.attrs {
            for key in object.keys.sorted() {
                rows.append(
                    DetailRow(
                        key: "attrs." + safe(key, limit: 64),
                        value: safe(render(object[key] ?? .null), limit: valueLimit)))
            }
        }
        return rows
    }

    private static func render(_ value: RecordJSON) -> String {
        switch value {
        case .null: return ""
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        default: return text(value)
        }
    }

    // MARK: Search

    /// Whether `needle` (any case, already trimmed) occurs in one of the strings.
    public static func contains(_ needle: String, in haystack: [String]) -> Bool {
        if needle.isEmpty { return true }
        return haystack.contains { $0.range(of: needle, options: [.caseInsensitive]) != nil }
    }

    // MARK: Newest first

    /// The order of the Timeline and the Network table: the newest row on top, by the row's
    /// time and then by id. A network record is written when the exchange ends, so its id is
    /// later than the rows written while it ran; the id alone would put it below a later row.
    public static func isNewer(
        _ ts: EpochMicroseconds, _ id: Int, than otherTs: EpochMicroseconds, _ otherId: Int
    ) -> Bool {
        ts != otherTs ? ts > otherTs : id > otherId
    }

    /// How many rows arrived after the person last saw the newest one. A late row can carry an
    /// older time and land in the middle of the list, so the count goes by id, not by place.
    public static func newCount(ids: some Sequence<Int>, seenId: Int) -> Int {
        ids.reduce(0) { $0 + ($1 > seenId ? 1 : 0) }
    }

    /// The row that Previous (`step` -1, the row above, newer) or Next (`step` +1, the row
    /// below, older) opens in the window of a row. `ids` are in the visible order.
    public static func neighbour(of id: Int, in ids: [Int], step: Int) -> Int? {
        guard let at = ids.firstIndex(of: id), ids.indices.contains(at + step) else { return nil }
        return ids[at + step]
    }
}
