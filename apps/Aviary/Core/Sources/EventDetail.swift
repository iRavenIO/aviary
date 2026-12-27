import AviaryKit
import Foundation
import Observation

/// Reads the bytes a `net` event or a step names as a blob (contract section 6). The daemon call
/// that backs it comes in a later task; until then the window gets no loader.
public protocol EventBlobLoading: Sendable {
    func blob(runId: String, eventId: Int, name: String) async throws -> (data: Data, cut: Bool)
}

/// How a blob is read.
public enum BlobKind: Sendable, Equatable {
    /// A JSON array of `[name, value]` pairs, shown as a table.
    case headers
    /// Bytes as sent: ordered JSON when they parse as JSON, else text.
    case body
    /// Long text of a step.
    case text
    /// The input of a tool call: ordered JSON when it parses, else text.
    case input
}

/// A blob the window has to fetch before it can show it.
public struct BlobSlot: Sendable, Equatable, Hashable {
    public let eventId: Int
    public let name: String
    public let kind: BlobKind
    /// For a body: the blob of the headers that hold its content type.
    public let headersName: String?
    /// The attribute that says the stored part is not whole, such as `requestBodyCut`. Aviary sets
    /// no limit on a body's size.
    public let cutKey: String?
    /// The event's attributes say the part was cut when it was captured.
    public let isCut: Bool

    public init(
        eventId: Int, name: String, kind: BlobKind, headersName: String? = nil,
        cutKey: String? = nil, isCut: Bool = false
    ) {
        self.isCut = isCut
        self.eventId = eventId
        self.name = name
        self.kind = kind
        self.headersName = headersName
        self.cutKey = cutKey
    }
}

/// One block of a tab.
public enum DetailPart: Sendable, Equatable {
    case table(title: String?, rows: [DetailRow])
    case text(title: String?, String)
    /// Text that already is ordered, pretty printed JSON.
    case json(title: String?, String)
    case blob(title: String?, BlobSlot)
    /// The event names no such blob.
    case notCaptured(title: String?)
    /// A sentence where there is nothing to show.
    case message(String)

    /// The text a Copy button takes from a part that needs no loading.
    public var staticText: String? {
        switch self {
        case .table(_, let rows): rows.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        case .text(_, let text), .json(_, let text), .message(let text): text
        case .blob, .notCaptured: nil
        }
    }
}

public struct DetailTab: Identifiable, Sendable, Equatable {
    public var id: String { title }
    public let title: String
    public let parts: [DetailPart]

    /// The blobs this tab needs, headers first: a body reads its content type from them. The
    /// window loads them when the tab is shown, not before.
    public var slots: [BlobSlot] {
        var out: [BlobSlot] = []
        for case .blob(_, let slot) in parts {
            if slot.kind == .headers { out.insert(slot, at: 0) } else { out.append(slot) }
        }
        return out
    }
}

/// How a loaded body is shown.
public enum BodyRender: Sendable, Equatable {
    case json(String)
    case text(String)
    /// An event stream, one entry per event; `omitted` events past the limit are not listed.
    case events([StreamEvent], omitted: Int)
    /// Bytes that are not text: only their number is shown.
    case binary(Int)
    /// JSON that passes a size bound: the text as it is, with a note that it was not formatted.
    case unformatted(String)
}

/// A loaded blob, made ready to draw. It is made once, off the main thread, when the bytes
/// arrive; drawing only reads it.
public enum BlobRender: Sendable, Equatable {
    case headers([DetailRow])
    /// Text with no formatting at all (long text of a step, headers that are not pairs).
    case plain(String)
    case body(BodyRender)
}

/// The data of one event of a stream.
public enum StreamData: Sendable, Equatable {
    case json(String)
    case text(String)
}

/// One event of a `text/event-stream` body.
public struct StreamEvent: Sendable, Equatable {
    public let name: String?
    public let data: StreamData
}

/// What the detail window of a row shows, as a pure function of the event and the
/// event joined to it. Everything from an event is plain text.
public enum EventDetail {
    /// A part keeps at most 1 MiB; the window never parses more than that.
    public static let maxBytes = 1_048_576
    public static let notCapturedText = "Not captured for this request"

    // MARK: Tabs

    public static func tabs(
        for event: Event, partner: Event? = nil, timeZone: TimeZone = .current
    ) -> [DetailTab] {
        switch event.kind {
        case .net, .blocked:
            return [
                DetailTab(title: "Overview", parts: [overview(event, timeZone: timeZone)]),
                DetailTab(
                    title: "Request",
                    parts: [
                        requestLine(event, timeZone: timeZone),
                        headersPart(event, TraceKeys.blobRequestHeaders),
                        bodyPart(
                            event, TraceKeys.blobRequestBody, headers: TraceKeys.blobRequestHeaders,
                            cut: TraceKeys.requestBodyCut),
                    ]),
                DetailTab(
                    title: "Response",
                    parts: [
                        statusLine(event, timeZone: timeZone),
                        headersPart(event, TraceKeys.blobResponseHeaders),
                        bodyPart(
                            event, TraceKeys.blobResponseBody,
                            headers: TraceKeys.blobResponseHeaders, cut: TraceKeys.responseBodyCut),
                    ]),
            ]
        case .tool:
            let call = EventRows.isToolResult(event) ? (partner ?? event) : event
            let result = EventRows.isToolResult(event) ? event : partner
            return [
                DetailTab(title: "Input", parts: [toolInput(call)]),
                DetailTab(title: "Result", parts: [toolResult(call: call, result: result)]),
                DetailTab(
                    title: "Details",
                    parts: [
                        .table(title: result == nil ? nil : "Call", rows: fields(call, timeZone))
                    ]
                        + (result.map { [.table(title: "Result", rows: fields($0, timeZone))] }
                            ?? [])),
            ]
        case .user, .assistant, .system:
            return [
                DetailTab(title: "Text", parts: [stepText(event)]),
                DetailTab(
                    title: "Details",
                    parts: [.table(title: nil, rows: fields(event, timeZone))]),
            ]
        default:
            return [
                DetailTab(
                    title: "Details",
                    parts: [.table(title: nil, rows: fields(event, timeZone))])
            ]
        }
    }

    /// The window's title: the kind and the row's summary, in plain text.
    public static func title(for event: Event) -> String {
        let word = EventRows.badge(for: event.kind).word.capitalized
        // A call says its tool and what it is about: "Bash: swift test", never the JSON of the input.
        if event.kind == .tool, !EventRows.isToolResult(event) {
            let words = EventRows.safe(ToolCallText.words(event.summary), limit: 80)
            if !words.isEmpty { return words }
        }
        let summary = EventRows.safe(event.summary, limit: 80)
        return summary.isEmpty ? word : "\(word): \(summary)"
    }

    /// For a tool call or result: the other half, found by `toolUseId` among `events`.
    public static func partner(of event: Event, in events: [Event]) -> Event? {
        guard event.kind == .tool, let key = event.toolUseId else { return nil }
        let wantResult = !EventRows.isToolResult(event)
        return events.first {
            $0.kind == .tool && $0.toolUseId == key && $0.id != event.id
                && EventRows.isToolResult($0) == wantResult
        }
    }

    // MARK: Parts

    private static func overview(_ event: Event, timeZone: TimeZone) -> DetailPart {
        let row = EventRows.networkRow(event, timeZone: timeZone)
        var rows: [DetailRow] = []
        func add(_ key: String, _ value: String) {
            if !value.isEmpty { rows.append(DetailRow(key: key, value: value)) }
        }
        add("Method", row.method)
        add("Host", row.host)
        add("Path", row.path)
        add("Status", row.status)
        rows.append(DetailRow(key: "Decision", value: row.isBlocked ? "Blocked" : "Allowed"))
        add("Rule", row.rule)
        add("Reason", row.reason)
        add("Sent", row.sent)
        add("Received", row.received)
        add("Duration", row.duration)
        add("Visibility", row.visibility)
        add("Time", row.time)
        return .table(title: nil, rows: rows)
    }

    private static func hasBlob(_ event: Event, _ name: String) -> Bool {
        guard case .object(let map)? = event.blobs, let value = map[name] else { return false }
        return value != .null
    }

    private static func requestLine(_ event: Event, timeZone: TimeZone) -> DetailPart {
        let row = EventRows.networkRow(event, timeZone: timeZone)
        let line = [row.method, row.host + row.path].filter { !$0.isEmpty }.joined(separator: " ")
        return .text(title: "Request line", line.isEmpty ? "Not known" : line)
    }

    private static func statusLine(_ event: Event, timeZone: TimeZone) -> DetailPart {
        let row = EventRows.networkRow(event, timeZone: timeZone)
        return .text(title: "Status", row.status.isEmpty ? "Not known" : row.status)
    }

    private static func isCut(_ event: Event, _ key: String) -> Bool {
        switch SessionUse.attr(event, key) {
        case .int(let n)?: n == 1
        case .double(let d)?: d == 1
        case .string(let s)?: s == "1"
        case .bool(let b)?: b
        default: false
        }
    }

    private static func headersPart(_ event: Event, _ name: String) -> DetailPart {
        guard hasBlob(event, name) else { return .notCaptured(title: "Headers") }
        return .blob(
            title: "Headers",
            BlobSlot(eventId: event.id, name: name, kind: .headers, headersName: nil, cutKey: nil))
    }

    private static func bodyPart(
        _ event: Event, _ name: String, headers: String, cut: String
    ) -> DetailPart {
        guard hasBlob(event, name) else { return .notCaptured(title: "Body") }
        return .blob(
            title: "Body",
            BlobSlot(
                eventId: event.id, name: name, kind: .body,
                headersName: hasBlob(event, headers) ? headers : nil, cutKey: cut,
                isCut: isCut(event, cut)))
    }

    private static func textSlot(_ event: Event, kind: BlobKind = .text) -> DetailPart? {
        guard hasBlob(event, TraceKeys.blobText) else { return nil }
        return .blob(
            title: nil,
            BlobSlot(
                eventId: event.id, name: TraceKeys.blobText, kind: kind, headersName: nil,
                cutKey: nil))
    }

    private static func stepText(_ event: Event) -> DetailPart {
        if let slot = textSlot(event) { return slot }
        let text = safeBlock(event.summary, limit: maxBytes)
        return text.isEmpty ? .message("No text was recorded.") : .text(title: nil, text)
    }

    private static func toolInput(_ call: Event) -> DetailPart {
        if let slot = textSlot(call, kind: .input) { return slot }
        switch SessionUse.attr(call, TraceKeys.input) {
        case .string(let s)?:
            if let pretty = OrderedJSON.pretty(Data(s.utf8)) { return .json(title: nil, pretty) }
            return .text(title: nil, safeBlock(s, limit: maxBytes))
        case .object(let map)?:
            return jsonPart(.object(map))
        case .array(let list)?:
            return jsonPart(.array(list))
        case .some(let other):
            return .text(title: nil, EventRows.safe(String(describing: other), limit: 1000))
        case nil:
            return .message("No input was recorded.")
        }
    }

    private static func jsonPart(_ value: RecordJSON) -> DetailPart {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(value), let pretty = OrderedJSON.pretty(data) {
            return .json(title: nil, pretty)
        }
        return .message("The input could not be shown.")
    }

    private static func toolResult(call: Event, result: Event?) -> DetailPart {
        guard let result else {
            return .message(call.status == .running ? "No result yet." : "No result was seen.")
        }
        if let slot = textSlot(result) { return slot }
        let text = safeBlock(result.summary, limit: maxBytes)
        return text.isEmpty ? .message("The result is empty.") : .text(title: nil, text)
    }

    // MARK: Fields with readable labels

    /// The event's own fields, then its attributes sorted by key, with readable labels.
    public static func fields(_ event: Event, _ timeZone: TimeZone = .current) -> [DetailRow] {
        var rows = [
            DetailRow(key: "Id", value: String(event.id)),
            DetailRow(key: "Time", value: EventRows.time(event.ts, timeZone: timeZone)),
            DetailRow(key: "Kind", value: event.kind.rawValue),
            DetailRow(key: "Source", value: event.source.rawValue),
            DetailRow(key: "Trust", value: event.trust.rawValue),
            DetailRow(key: "Status", value: event.status.rawValue),
        ]
        if let id = event.toolUseId {
            rows.append(DetailRow(key: "Tool use id", value: EventRows.safe(id, limit: 100)))
        }
        if case .object(let object)? = event.attrs {
            for key in object.keys.sorted() {
                let value = EventRows.safe(
                    render(object[key] ?? .null), limit: EventRows.valueLimit)
                rows.append(DetailRow(key: label(forKey: key), value: value))
            }
        }
        return rows
    }

    private static let labels: [String: String] = [
        "bytesUp": "Sent", "bytesDown": "Received", "durationMs": "Duration (ms)",
        "ruleId": "Rule", "statusCode": "Status", "proto": "Protocol",
        "inputTokens": "Input tokens", "outputTokens": "Output tokens",
    ]

    /// "toolUseId" becomes "Tool use id"; a few keys have a fixed label.
    public static func label(forKey key: String) -> String {
        let clean = EventRows.safe(key, limit: 64)
        if let fixed = labels[clean] { return fixed }
        var words = ""
        for scalar in clean.unicodeScalars {
            if scalar.properties.isUppercase && !words.isEmpty {
                words.append(" ")
                words.unicodeScalars.append(contentsOf: String(scalar).lowercased().unicodeScalars)
            } else if scalar == "_" || scalar == "-" {
                words.append(" ")
            } else {
                words.unicodeScalars.append(scalar)
            }
        }
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static func render(_ value: RecordJSON) -> String {
        switch value {
        case .null: return ""
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: Loaded bytes

    /// Like `EventRows.safe`, but keeps line breaks and tabs, so a body reads as written.
    public static func safeBlock(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        for scalar in text.unicodeScalars {
            if count >= limit {
                out.append("\u{2026}")
                break
            }
            if scalar == "\n" || scalar == "\t" {
                out.append(scalar)
            } else if scalar == "\r" {
                count += 1
                continue
            } else {
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse,
                    .surrogate, .unassigned:
                    out.append(contentsOf: String(format: "<U+%04X>", scalar.value).unicodeScalars)
                default:
                    out.append(scalar)
                }
            }
            count += 1
        }
        return String(out)
    }

    /// The rows of a headers blob: a JSON array of `[name, value]` pairs in the order sent.
    /// Nil when the bytes are not that.
    public static func headerRows(_ data: Data) -> [DetailRow]? {
        guard data.count <= maxBytes,
            let object = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return nil }
        var rows: [DetailRow] = []
        for item in object.prefix(1000) {
            guard let pair = item as? [Any], pair.count == 2, let name = pair[0] as? String,
                let value = pair[1] as? String
            else { return nil }
            rows.append(
                DetailRow(
                    key: EventRows.safe(name, limit: 100),
                    value: EventRows.safe(value, limit: EventRows.valueLimit)))
        }
        return rows
    }

    /// The content type among header rows, in lower case without parameters.
    public static func contentType(in rows: [DetailRow]) -> String? {
        guard
            let value = rows.first(where: { $0.key.lowercased() == "content-type" })?.value
        else { return nil }
        return value.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    /// The most events of a stream the window lists.
    public static let maxStreamEvents = 500

    /// Makes a loaded blob ready to draw. Pure and slow for big input, so callers run it off the
    /// main thread and keep the result. `contentType` is that of a body's headers, when known.
    public static func render(_ slot: BlobSlot, data: Data, contentType: String?) -> BlobRender {
        switch slot.kind {
        case .headers:
            if let rows = headerRows(data) { return .headers(rows) }
            return .plain(plainText(data))
        case .text:
            return .plain(plainText(data))
        case .input:
            return .body(renderBody(data, contentType: nil))
        case .body:
            return .body(renderBody(data, contentType: contentType))
        }
    }

    /// The text of at most 1 MiB of bytes, or nil when they are not UTF-8 text (or hold a NUL).
    /// A cut that lands inside one character gives up to three bytes back.
    public static func decode(_ data: Data) -> String? {
        var bounded = data.count > maxBytes ? Data(data.prefix(maxBytes)) : data
        var decoded = String(data: bounded, encoding: .utf8)
        if decoded == nil, data.count > maxBytes {
            for drop in 1...3 where decoded == nil {
                bounded = Data(data.prefix(maxBytes - drop))
                decoded = String(data: bounded, encoding: .utf8)
            }
        }
        guard !bounded.contains(0) else { return nil }
        return decoded
    }

    /// "Binary, 12 bytes".
    public static func binaryText(_ count: Int) -> String {
        "Binary, \(count) \(count == 1 ? "byte" : "bytes")"
    }

    /// Bytes as plain text, never as JSON; the count for bytes that are not text.
    public static func plainText(_ data: Data) -> String {
        guard let text = decode(data) else { return binaryText(data.count) }
        return safeBlock(text, limit: maxBytes)
    }

    /// The note under a part that is cut: the capture cut it (the event's attributes say so),
    /// the window shows only the first 1 MiB of it, or the daemon's reply is cut.
    public static func cutNote(dataCount: Int, daemonCut: Bool, capturedCut: Bool) -> String? {
        if capturedCut || dataCount > maxBytes { return "Cut at 1 MB" }
        if daemonCut { return "Cut at \(SessionText.bytes(Int64(dataCount)))" }
        return nil
    }

    /// A body as ordered JSON when it parses as JSON, else as plain text. An event stream is
    /// listed event by event. Bytes that are not UTF-8 text give only their count. Never more
    /// than 1 MiB is read.
    public static func renderBody(_ data: Data, contentType: String?) -> BodyRender {
        guard let text = decode(data) else { return .binary(data.count) }
        if contentType == "text/event-stream" {
            let parsed = parseEventStream(text)
            return .events(parsed.events, omitted: parsed.omitted)
        }
        if OrderedJSON.looksLikeJSON(data) {
            var budget = OrderedJSON.maxOutputBytes
            switch OrderedJSON.format(data, budget: &budget) {
            case .formatted(let pretty): return .json(pretty)
            case .tooLarge: return .unformatted(safeBlock(text, limit: maxBytes))
            case .invalid: break
            }
        }
        return .text(safeBlock(text, limit: maxBytes))
    }

    /// Splits a server-sent event stream into its events. Each has an optional `event:` name
    /// and the lines of its `data:` joined by line breaks; the data is ordered JSON when it
    /// parses. Comment lines and events with no data are skipped.
    public static func parseEventStream(_ text: String) -> (events: [StreamEvent], omitted: Int) {
        var events: [StreamEvent] = []
        var omitted = 0
        // One bound on the formatted text of all events together.
        var budget = OrderedJSON.maxOutputBytes
        var name: String?
        var lines: [String] = []
        func flush() {
            defer {
                name = nil
                lines = []
            }
            guard !lines.isEmpty else { return }
            if events.count >= maxStreamEvents {
                omitted += 1
                return
            }
            let joined = lines.joined(separator: "\n")
            let data: StreamData
            if case .formatted(let pretty) = OrderedJSON.format(Data(joined.utf8), budget: &budget)
            {
                data = .json(pretty)
            } else {
                data = .text(safeBlock(joined, limit: maxBytes))
            }
            events.append(
                StreamEvent(name: name.map { EventRows.safe($0, limit: 100) }, data: data))
        }
        // "\r\n" is one Character in Swift, so line ends are made plain first.
        let plain = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for line in plain.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
            } else if line.hasPrefix(":") {
                continue
            } else {
                let parts = line.split(
                    separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let field = String(parts[0])
                var value = parts.count > 1 ? String(parts[1]) : ""
                if value.hasPrefix(" ") { value.removeFirst() }
                if field == "event" {
                    name = value
                } else if field == "data" {
                    lines.append(value)
                }
            }
        }
        flush()
        return (events, omitted)
    }
}

/// Pretty prints JSON text and keeps the order of the keys, which a dictionary does not. The
/// numbers and strings stay as written. One pass over the bytes into one buffer, so the time and
/// the memory grow with the input and never with the nesting. Hard bounds: input over
/// `maxInputBytes`, output over the budget (`maxOutputBytes` unless a caller gives less) and
/// nesting deeper than 64 levels are refused.
public enum OrderedJSON {
    public static let maxDepth = 64
    /// The most input that is formatted. A body above it is shown as the text it is.
    public static let maxInputBytes = 256 * 1024
    /// The most formatted text one call makes.
    public static let maxOutputBytes = 1_048_576

    public enum Result: Sendable, Equatable {
        case formatted(String)
        /// Valid so far, but the input or the output passes a bound.
        case tooLarge
        case invalid
    }

    /// Whether text could be a JSON document: its first byte opens a value.
    public static func looksLikeJSON(_ data: Data) -> Bool {
        for byte in data.prefix(64) {
            if [0x20, 0x09, 0x0A, 0x0D].contains(byte) { continue }
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { return true }
            return "{[\"tfn-0123456789".utf8.contains(byte)
        }
        return false
    }

    /// Formats `data`. `budget` is the output still allowed and is lowered by what is used, so a
    /// caller that formats many pieces holds them all to one bound.
    public static func format(_ data: Data, budget: inout Int) -> Result {
        guard data.count <= maxInputBytes else { return .tooLarge }
        var parser = Parser(bytes: Array(data), limit: min(budget, maxOutputBytes))
        if parser.bytes.starts(with: [0xEF, 0xBB, 0xBF]) { parser.index = 3 }
        parser.skipSpace()
        guard parser.value(depth: 0) else {
            return parser.overflow ? .tooLarge : .invalid
        }
        parser.skipSpace()
        guard parser.index == parser.bytes.count else { return .invalid }
        budget -= parser.out.count
        return .formatted(
            EventDetail.safeBlock(
                String(decoding: parser.out, as: UTF8.self), limit: maxOutputBytes))
    }

    /// The formatted text, or nil for anything that is not one JSON value or passes a bound.
    public static func pretty(_ data: Data) -> String? {
        var budget = maxOutputBytes
        if case .formatted(let text) = format(data, budget: &budget) { return text }
        return nil
    }

    private struct Parser {
        let bytes: [UInt8]
        let limit: Int
        var index = 0
        var out: [UInt8] = []
        var overflow = false

        init(bytes: [UInt8], limit: Int) {
            self.bytes = bytes
            self.limit = max(0, limit)
            out.reserveCapacity(min(bytes.count * 2, limit))
        }

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
        }

        /// False, with `overflow` set, when the output would pass its limit.
        mutating func room(_ more: Int) -> Bool {
            if out.count + more > limit {
                overflow = true
                return false
            }
            return true
        }

        mutating func put(_ byte: UInt8) -> Bool {
            guard room(1) else { return false }
            out.append(byte)
            return true
        }

        mutating func put(_ text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard room(count) else { return false }
            text.withUTF8Buffer { out.append(contentsOf: $0) }
            return true
        }

        mutating func indent(_ level: Int) -> Bool {
            guard room(level * 2) else { return false }
            out.append(contentsOf: repeatElement(0x20, count: level * 2))
            return true
        }

        mutating func value(depth: Int) -> Bool {
            guard depth <= OrderedJSON.maxDepth, index < bytes.count else { return false }
            skipSpace()
            guard index < bytes.count else { return false }
            switch bytes[index] {
            case UInt8(ascii: "{"): return container(depth: depth, open: 0x7B, close: 0x7D)
            case UInt8(ascii: "["): return container(depth: depth, open: 0x5B, close: 0x5D)
            case UInt8(ascii: "\""): return string()
            case UInt8(ascii: "t"): return word("true")
            case UInt8(ascii: "f"): return word("false")
            case UInt8(ascii: "n"): return word("null")
            default: return number()
            }
        }

        mutating func word(_ text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard index + count <= bytes.count else { return false }
            let same = text.withUTF8Buffer { word in
                (0..<count).allSatisfy { bytes[index + $0] == word[$0] }
            }
            guard same, put(text) else { return false }
            index += count
            return true
        }

        /// -?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?, copied as written.
        mutating func number() -> Bool {
            let start = index
            func digits() -> Bool {
                let before = index
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
                return index > before
            }
            if index < bytes.count, bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count else { return false }
            if bytes[index] == 0x30 {
                index += 1
            } else if !digits() {
                return false
            }
            if index < bytes.count, bytes[index] == 0x2E {
                index += 1
                if !digits() { return false }
            }
            if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                index += 1
                if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
                if !digits() { return false }
            }
            guard room(index - start) else { return false }
            out.append(contentsOf: bytes[start..<index])
            return true
        }

        /// The string as written, quotes included.
        mutating func string() -> Bool {
            let start = index
            index += 1
            while index < bytes.count {
                let b = bytes[index]
                if b == UInt8(ascii: "\"") {
                    index += 1
                    guard room(index - start) else { return false }
                    out.append(contentsOf: bytes[start..<index])
                    return true
                }
                if b < 0x20 { return false }
                index += b == UInt8(ascii: "\\") ? 2 : 1
            }
            return false
        }

        /// An array or an object: one item to a line, two spaces to a level.
        mutating func container(depth: Int, open: UInt8, close: UInt8) -> Bool {
            let isObject = open == 0x7B
            index += 1
            skipSpace()
            if index < bytes.count, bytes[index] == close {
                index += 1
                return put(open) && put(close)
            }
            guard put(open), put("\n") else { return false }
            while true {
                guard indent(depth + 1) else { return false }
                if isObject {
                    skipSpace()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: "\""), string() else {
                        return false
                    }
                    skipSpace()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
                        return false
                    }
                    index += 1
                    guard put(": ") else { return false }
                }
                guard value(depth: depth + 1) else { return false }
                skipSpace()
                guard index < bytes.count else { return false }
                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                    guard put(",\n") else { return false }
                } else if bytes[index] == close {
                    index += 1
                    break
                } else {
                    return false
                }
            }
            return put("\n") && indent(depth) && put(close)
        }
    }
}

/// What a blob of the open window is doing.
public enum BlobState: Equatable, Sendable {
    case loading
    case loaded(Data, cut: Bool)
    case failed(String)
}

/// The blobs of the open detail window. It loads the blobs of the tab that is shown, one after
/// the other, and no others; a blob already loaded or loading is not asked for again, and a
/// failed one is asked for again when its tab is shown again.
@MainActor @Observable
public final class EventBlobStore {
    public static let failureText = "This part could not be loaded."

    public private(set) var states: [BlobSlot: BlobState]
    /// What each loaded blob looks like, made once when the bytes arrived.
    public private(set) var renders: [BlobSlot: BlobRender] = [:]
    /// How many blobs were made ready; a test uses it to show that drawing makes none.
    public private(set) var madeCount = 0
    @ObservationIgnored private let runId: String
    @ObservationIgnored private let loader: (any EventBlobLoading)?

    /// - Parameters:
    ///   - loader: nil while no daemon call is wired; nothing then loads.
    ///   - initial: blobs that are already loaded; they are made ready here, on the caller's
    ///     thread, so this is for tests and previews.
    public init(
        runId: String, loader: (any EventBlobLoading)?, initial: [BlobSlot: BlobState] = [:]
    ) {
        self.runId = runId
        self.loader = loader
        self.states = initial
        let loaded = initial.compactMap { slot, state -> (BlobSlot, Data)? in
            if case .loaded(let data, _) = state { return (slot, data) }
            return nil
        }
        for (slot, data) in loaded.sorted(by: { $0.0.kind == .headers && $1.0.kind != .headers }) {
            renders[slot] = EventDetail.render(
                slot, data: data, contentType: contentType(for: slot))
            madeCount += 1
        }
    }

    public var canLoad: Bool { loader != nil }

    /// Forgets the blobs of other events, so memory stays bounded as the person pages on.
    public func keep(eventId: Int) {
        states = states.filter { $0.key.eventId == eventId }
        renders = renders.filter { $0.key.eventId == eventId }
    }

    /// The content type of the headers a body names, once those are loaded.
    private func contentType(for slot: BlobSlot) -> String? {
        guard slot.kind == .body, let name = slot.headersName,
            case .headers(let rows)? = renders[
                BlobSlot(eventId: slot.eventId, name: name, kind: .headers)]
        else { return nil }
        return EventDetail.contentType(in: rows)
    }

    public func load(_ tab: DetailTab?) async {
        guard loader != nil, let tab else { return }
        for slot in tab.slots {
            // A cancelled caller starts nothing new; what it began still finishes.
            if Task.isCancelled { return }
            switch states[slot] {
            case .loading, .loaded: continue
            case .failed, nil: break
            }
            states[slot] = .loading
            // The fetch does not belong to the caller's task. The window starts a new load when
            // the shown tab is set, which cancels the first one; that second load skips a slot
            // that is loading, so a fetch that stopped with its caller would leave the slot on
            // "Loading..." for good.
            await Task { await self.fetch(slot) }.value
        }
    }

    private func fetch(_ slot: BlobSlot) async {
        guard let loader else { return }
        do {
            let blob = try await loader.blob(runId: runId, eventId: slot.eventId, name: slot.name)
            // Formatting can be slow for a big body: it runs off the main thread, once.
            let type = contentType(for: slot)
            let data = blob.data
            let made = await Task.detached(priority: .userInitiated) {
                EventDetail.render(slot, data: data, contentType: type)
            }.value
            // `keep` drops the slots of an event the person has left; its answer is not kept.
            guard states[slot] == .loading else { return }
            renders[slot] = made
            madeCount += 1
            states[slot] = .loaded(blob.data, cut: blob.cut)
        } catch {
            guard states[slot] == .loading else { return }
            states[slot] = .failed(Self.failureText)
        }
    }
}
