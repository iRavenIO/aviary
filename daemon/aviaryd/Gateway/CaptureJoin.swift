import AviaryStorage
import Foundation

/// Joins the `capture` chunks of one VM's exchanges until the exchange record that names them
/// arrives. The bytes are inert: nothing here reads them. Each part is
/// appended, chunk by chunk, to a spool file of the blob store with its running SHA-256 and
/// SHA-384, so no part is ever held in memory whole. There is no limit on a part's size or
/// on open exchanges; the disk reserve is the only bound.
///
/// A chunk out of order, a duplicate, or one after `last` drops its whole part and its spool.
/// A part counts as complete only after its `last` chunk, whose size and SHA-384 are checked
/// against the bytes that came. A part that is `cut`, or whose size or digest does not match,
/// is still stored, and says so (`loss`), so the record sink writes a `loss` event for it.
///
/// A value, not a class: the sink keeps one per VM inside its own lock. The spools it holds are
/// reference types; only this value and the sink's lock touch them.
struct CaptureJoin: Sendable {
    /// A part of an exchange (`part` of the wire record).
    enum Part: String, Sendable, CaseIterable {
        case requestHeaders = "request-headers"
        case requestBody = "request-body"
        case responseHeaders = "response-headers"
        case responseBody = "response-body"

        var isBody: Bool { self == .requestBody || self == .responseBody }

        /// The name the event's `blobs` gives it (see `docs/trace-contract.md`).
        var blobName: String {
            switch self {
            case .requestHeaders: return "requestHeaders"
            case .requestBody: return "requestBody"
            case .responseHeaders: return "responseHeaders"
            case .responseBody: return "responseBody"
            }
        }
    }

    /// Why a complete part is not the whole part the proxy saw.
    enum Loss: String, Sendable, Equatable {
        /// The proxy did not send every byte (`cut`).
        case cut = "the proxy did not send the whole part"
        /// The bytes that came do not have the size or the SHA-384 of the last chunk.
        case digestMismatch = "digest mismatch"
    }

    /// A complete part, in its spool file.
    struct Joined: Sendable, Equatable {
        var spool: BlobSpool.Finished
        /// The sender kept less than the whole part.
        var cut: Bool
        /// Set when the part is stored but is not the whole part.
        var loss: Loss?

        var size: Int { Int(clamping: spool.size) }
    }

    /// What `take` hands over: the complete parts of one exchange and their total size.
    struct Taken: Sendable, Equatable {
        var parts: [Part: Joined]
        var size: Int

        /// The parts stored with a loss, in the order of `Part`.
        var losses: [(part: Part, loss: Loss)] {
            Part.allCases.compactMap { part in parts[part]?.loss.map { (part, $0) } }
        }

        static func == (a: Taken, b: Taken) -> Bool { a.parts == b.parts && a.size == b.size }
    }

    private struct PartState: Sendable {
        var spool: BlobSpool?
        var next = 0
        var cut = false
        var complete = false
        var dropped = false
        var finished: BlobSpool.Finished?
        var loss: Loss?
    }

    private struct Open: Sendable {
        var parts: [Part: PartState] = [:]
        var size: Int { parts.values.reduce(0) { $0 + Int(clamping: $1.spool?.size ?? 0) } }
        /// Parts that started and were neither complete nor already counted as dropped.
        var unfinished: Int { parts.values.filter { !$0.complete && !$0.dropped }.count }
    }

    /// Makes the spool of a new part. Nil keeps no file (a sink without a blob store): the part
    /// is then only hashed.
    private let makeSpool: @Sendable () -> BlobSpool
    private var open: [UInt64: Open] = [:]
    /// The keys of exchanges already taken, until the run ends: their late
    /// chunks were counted as lost by `take` and are dropped with no count and no file.
    private var takenKeys: Set<UInt64> = []
    private var waitingBytes = 0
    /// The bytes spooled for open exchanges, kept as a running total, so no call
    /// costs more with the number of open exchanges.
    private var openBytes = 0

    /// Parts dropped for order, and chunks for an exchange that never began (seq 0). Each is a
    /// `capture` loss.
    private(set) var droppedParts = 0
    /// Parts lost without a drop: a part that began and never ended, and an
    /// exchange record whose `captureKey` no part ever came for. Each is a `capture` loss.
    private(set) var lostParts = 0

    init(store: BlobStore? = nil) {
        if let store {
            makeSpool = { store.openSpool() }
        } else {
            makeSpool = { BlobSpool(url: nil, failure: nil) }
        }
    }

    var dropTotal: Int { droppedParts + lostParts }
    var openExchanges: Int { open.count }
    /// Whether the join still has state to keep: open exchanges or taken keys.
    var isEmpty: Bool { open.isEmpty && takenKeys.isEmpty }
    /// Bytes spooled for open exchanges and for exchanges taken but not yet released.
    var heldBytes: Int { openBytes + waitingBytes }

    /// Adds one chunk. A chunk that breaks a rule drops its part, never the sink. Without
    /// `keepsBodies` a chunk of a body is let go here, before any spool file is made. That is
    /// what the person asked for, so it is no loss.
    mutating func add(_ chunk: GatewayCapture, keepsBodies: Bool = true) {
        guard let part = Part(rawValue: chunk.part) else { return }
        let key = chunk.exchange
        if takenKeys.contains(key) { return }
        if !keepsBodies, part.isBody {
            // The exchange is known, so `take` does not count its capture as lost.
            if chunk.seq == 0, open[key] == nil { open[key] = Open() }
            return
        }
        // A chunk of a part that never began (no seq 0) keeps no state: it is
        // counted as a loss and let go, so invented keys cost no memory and no file.
        guard open[key]?.parts[part] != nil || chunk.seq == 0 else {
            droppedParts += 1
            return
        }
        if open[key] == nil { open[key] = Open() }
        var state = open[key]?.parts[part] ?? PartState()
        if state.dropped { return }
        // A chunk after `last`, a duplicate, a gap, or a part that does not start at 0.
        guard !state.complete, chunk.seq == state.next else {
            drop(part, of: key)
            return
        }
        let spool = state.spool ?? makeSpool()
        spool.append(chunk.data)
        openBytes += chunk.data.count
        state.spool = spool
        state.next += 1
        state.cut = state.cut || chunk.cut
        if chunk.last {
            let finished = spool.finish()
            state.complete = true
            state.finished = finished
            if finished.size != chunk.size || finished.sha384 != chunk.sha384 {
                state.loss = .digestMismatch
            } else if state.cut {
                state.loss = .cut
            }
        }
        open[key]?.parts[part] = state
    }

    /// Removes the exchange `key` and returns its complete parts, or nil when it has none. The
    /// spools of parts that never ended are removed. The returned spools belong to the caller,
    /// which stores them and then removes them with `discard(_:store:)`.
    mutating func take(_ key: UInt64) -> Taken? {
        takenKeys.insert(key)
        guard let exchange = open.removeValue(forKey: key) else {
            // The record names a capture and no part of it came.
            lostParts += 1
            return nil
        }
        openBytes = max(0, openBytes - exchange.size)
        lostParts += exchange.unfinished
        var parts: [Part: Joined] = [:]
        var size = 0
        for (part, state) in exchange.parts {
            guard state.complete, !state.dropped, let finished = state.finished else {
                state.spool?.discard()
                continue
            }
            parts[part] = Joined(spool: finished, cut: state.cut, loss: state.loss)
            size += Int(clamping: finished.size)
        }
        guard !parts.isEmpty else { return nil }
        waitingBytes += size
        return Taken(parts: parts, size: size)
    }

    /// The bytes of a taken exchange are written or discarded.
    mutating func release(_ size: Int) {
        waitingBytes = max(0, waitingBytes - size)
    }

    /// The run ended: every open exchange is dropped and its spool files removed. Exchanges
    /// already taken stay counted and keep their spools until they are written.
    /// Returns the number of parts lost so: each began and was not stored.
    @discardableResult
    mutating func clear() -> Int {
        var lost = 0
        for exchange in open.values {
            for state in exchange.parts.values {
                state.spool?.discard()
                if !state.dropped { lost += 1 }
            }
        }
        open = [:]
        openBytes = 0
        takenKeys = []
        return lost
    }

    /// Removes the spool files of a taken exchange once it is written or dropped.
    static func discard(_ taken: Taken) {
        for joined in taken.parts.values {
            if let url = joined.spool.url { unlink(url.path) }
        }
    }

    /// Removes the spool of one part and keeps a mark, so its later chunks are dropped too.
    private mutating func drop(_ part: Part, of key: UInt64) {
        let spooled = Int(clamping: open[key]?.parts[part]?.spool?.size ?? 0)
        openBytes = max(0, openBytes - spooled)
        open[key]?.parts[part]?.spool?.discard()
        open[key]?.parts[part] = PartState(dropped: true)
        droppedParts += 1
    }
}
