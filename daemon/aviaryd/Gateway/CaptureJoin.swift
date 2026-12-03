import Foundation

/// Joins the `capture` chunks of one VM's exchanges in memory until the exchange record that
/// names them arrives (ruling E25). The bytes are inert: nothing here reads them, only counts
/// them. Every bound is fixed:
///
/// - a part keeps at most `maxPartBytes`; a longer join drops that part;
/// - at most `maxOpenExchanges` exchanges are open; the oldest is dropped to make room;
/// - open bytes plus the bytes waiting to be written stay within `maxBytes`; the oldest open
///   exchange is dropped to make room, and when none is left the new chunk is dropped.
///
/// A chunk out of order, a duplicate, or one after `last` drops its whole part. A part counts as
/// complete only after its `last` chunk, so a part that never ended is never stored.
///
/// A value, not a class: the sink keeps one per VM inside its own lock.
struct CaptureJoin: Sendable {
    /// A part of an exchange (`part` of the wire record).
    enum Part: String, Sendable, CaseIterable {
        case requestHeaders = "request-headers"
        case requestBody = "request-body"
        case responseHeaders = "response-headers"
        case responseBody = "response-body"

        /// The name the event's `blobs` gives it (trace contract, section 6).
        var blobName: String {
            switch self {
            case .requestHeaders: return "requestHeaders"
            case .requestBody: return "requestBody"
            case .responseHeaders: return "responseHeaders"
            case .responseBody: return "responseBody"
            }
        }
    }

    /// A complete part.
    struct Joined: Sendable, Equatable {
        var bytes: Data
        /// The sender kept less than the whole part.
        var cut: Bool
    }

    /// What `take` hands over: the complete parts of one exchange and their total size, which the
    /// join keeps counting until `release`.
    struct Taken: Sendable, Equatable {
        var parts: [Part: Joined]
        var size: Int
    }

    static let maxPartBytes = 1 << 20
    static let maxOpenExchanges = 32
    static let maxBytes = 48 << 20

    private struct PartState: Sendable {
        var data = Data()
        var next = 0
        var cut = false
        var complete = false
        var dropped = false
    }

    private struct Open: Sendable {
        var parts: [Part: PartState] = [:]
        var size: Int { parts.values.reduce(0) { $0 + $1.data.count } }
    }

    private let maxPart: Int
    private let maxOpen: Int
    private let maxTotal: Int
    private var open: [UInt64: Open] = [:]
    /// Keys of the open exchanges, oldest first.
    private var order: [UInt64] = []
    private var openBytes = 0
    private var waitingBytes = 0

    /// Parts dropped for order, size or space, and exchanges dropped for room. For the log.
    private(set) var droppedParts = 0
    private(set) var droppedExchanges = 0

    init(
        maxPartBytes: Int = CaptureJoin.maxPartBytes,
        maxOpenExchanges: Int = CaptureJoin.maxOpenExchanges, maxBytes: Int = CaptureJoin.maxBytes
    ) {
        self.maxPart = maxPartBytes
        self.maxOpen = max(1, maxOpenExchanges)
        self.maxTotal = maxBytes
    }

    var dropTotal: Int { droppedParts + droppedExchanges }
    var openExchanges: Int { open.count }
    /// Bytes held: open exchanges and exchanges taken but not yet released.
    var heldBytes: Int { openBytes + waitingBytes }

    /// Adds one chunk. A chunk that breaks a rule drops its part, never the sink.
    mutating func add(_ chunk: GatewayCapture) {
        guard let part = Part(rawValue: chunk.part) else { return }
        let key = chunk.exchange
        if open[key] == nil {
            while open.count >= maxOpen { evictOldest() }
            open[key] = Open()
            order.append(key)
        }
        var state = open[key]?.parts[part] ?? PartState()
        if state.dropped { return }
        // A chunk after `last`, a duplicate, a gap, or a part that does not start at 0.
        guard !state.complete, chunk.seq == state.next,
            state.data.count + chunk.data.count <= maxPart
        else {
            drop(part, of: key)
            return
        }
        // Room for the bytes: the oldest open exchange goes first, which may be this one.
        while heldBytes + chunk.data.count > maxTotal {
            guard let oldest = order.first else { break }
            evictOldest()
            if oldest == key {
                droppedParts += 1
                return
            }
        }
        guard heldBytes + chunk.data.count <= maxTotal else {
            drop(part, of: key)
            return
        }
        state.data.append(contentsOf: chunk.data)
        state.next += 1
        state.cut = state.cut || chunk.cut
        state.complete = chunk.last
        openBytes += chunk.data.count
        open[key]?.parts[part] = state
    }

    /// Removes the exchange `key` and returns its complete parts, or nil when it has none. The
    /// bytes of the returned parts stay counted until `release(_:)`.
    mutating func take(_ key: UInt64) -> Taken? {
        guard let exchange = open.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        openBytes -= exchange.size
        var parts: [Part: Joined] = [:]
        var size = 0
        for (part, state) in exchange.parts where state.complete && !state.dropped {
            parts[part] = Joined(bytes: state.data, cut: state.cut)
            size += state.data.count
        }
        guard !parts.isEmpty else { return nil }
        waitingBytes += size
        return Taken(parts: parts, size: size)
    }

    /// The bytes of a taken exchange are written or discarded.
    mutating func release(_ size: Int) {
        waitingBytes = max(0, waitingBytes - size)
    }

    /// The run ended: every open exchange is dropped. Bytes already taken stay counted.
    mutating func clear() {
        open = [:]
        order = []
        openBytes = 0
    }

    private mutating func evictOldest() {
        guard let key = order.first else { return }
        order.removeFirst()
        if let exchange = open.removeValue(forKey: key) { openBytes -= exchange.size }
        droppedExchanges += 1
    }

    /// Frees the bytes of one part and keeps a mark, so its later chunks are dropped too.
    private mutating func drop(_ part: Part, of key: UInt64) {
        let freed = open[key]?.parts[part]?.data.count ?? 0
        openBytes -= freed
        open[key]?.parts[part] = PartState(dropped: true)
        droppedParts += 1
    }
}
