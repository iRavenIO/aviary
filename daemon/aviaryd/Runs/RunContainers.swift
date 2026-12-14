import AviaryKit
import Foundation
import Synchronization

/// The container frames of one run (next version plan, K5; K4 review SF-3). The guest sends
/// them only while the host watches. They never enter the run's inbox, so a log flood cannot
/// end the run: the last list replaces the one before, and each container's log is a ring of
/// `ContainerLimits.logKeptBytes`. Posts come from the pump; reads from the coordinator.
final class RunContainers: Sendable {
    struct Chunk {
        /// The daemon's own number: one counter per run, so it only grows, even when a log
        /// begins again or is dropped and kept again.
        var sequence: Int
        var data: [UInt8]
    }

    struct Log {
        var chunks: [Chunk] = []
        var bytes = 0
        /// The guest's number of the last chunk; a lower one means a new watch began.
        var guestSequence = -1
        /// A client whose `after` is below this number lost bytes: it is the first chunk of a
        /// new watch or of a log kept again (everything before it is gone), or the newest
        /// chunk dropped to keep the ring small.
        var lostThrough = 0
        var touched = 0
    }

    struct Read: Equatable {
        var data: [UInt8]
        var next: Int
        var missed: Bool
    }

    private struct State {
        var rows: [GuestContainerRow]?
        var listedAt: EpochMicroseconds?
        var logs: [String: Log] = [:]
        /// The ids whose log the host asked for: chunks of any other id are dropped.
        var watched: Set<String> = []
        var sequence = 0
        var clock = 0
    }

    private let state = Mutex(State())
    private let maxLogs: Int
    private let keptBytes: Int

    init(maxLogs: Int = ContainerLimits.logsKept, keptBytes: Int = ContainerLimits.logKeptBytes)
    {
        self.maxLogs = maxLogs
        self.keptBytes = keptBytes
    }

    /// Keeps a `containers` or `containerLog` frame. False for any other message, which the
    /// caller handles as before.
    func receive(_ message: GuestControlMessage, at now: EpochMicroseconds) -> Bool {
        switch message {
        case .containers(let rows):
            state.withLock {
                $0.rows = rows
                $0.listedAt = now
            }
            return true
        case .containerLog(let chunk):
            state.withLock { keep(chunk, in: &$0) }
            return true
        default:
            return false
        }
    }

    private func keep(_ chunk: GuestContainerLog, in s: inout State) {
        guard s.watched.contains(chunk.id), !chunk.data.isEmpty else { return }
        s.clock += 1
        s.sequence += 1
        var log: Log
        if let kept = s.logs[chunk.id] {
            log = kept
        } else {
            if s.logs.count >= maxLogs,
                let oldest = s.logs.min(by: { $0.value.touched < $1.value.touched })?.key
            {
                s.logs[oldest] = nil
            }
            // A client that read an earlier copy of this log clears it first.
            log = Log(lostThrough: s.sequence)
        }
        if chunk.sequence <= log.guestSequence {
            // The guest numbers chunks from 0 per watch: a new watch read the log again.
            log.chunks = []
            log.bytes = 0
            log.lostThrough = s.sequence
        }
        log.guestSequence = chunk.sequence
        log.chunks.append(Chunk(sequence: s.sequence, data: chunk.data))
        log.bytes += chunk.data.count
        while log.bytes > keptBytes, let first = log.chunks.first {
            log.chunks.removeFirst()
            log.bytes -= first.data.count
            log.lostThrough = first.sequence
        }
        log.touched = s.clock
        s.logs[chunk.id] = log
    }

    /// The last list and when it came; nil before the first.
    var list: (rows: [GuestContainerRow], at: EpochMicroseconds)? {
        state.withLock { s in s.rows.flatMap { rows in s.listedAt.map { (rows, $0) } } }
    }

    /// True when `id` is in the last list.
    func isListed(_ id: String) -> Bool {
        state.withLock { $0.rows?.contains { $0.id == id } ?? false }
    }

    /// The ids whose log chunks are kept from now on. A log no longer watched stays readable
    /// until it is pushed out.
    func setWatched(_ ids: Set<String>) {
        state.withLock { $0.watched = ids }
    }

    /// The kept bytes of `id` after the daemon's number `after`, whole chunks up to `limit`.
    func read(_ id: String, after: Int, limit: Int = ContainerLimits.logReplyBytes) -> Read {
        state.withLock { s in
            guard var log = s.logs[id] else {
                return Read(data: [], next: max(after, 0), missed: false)
            }
            s.clock += 1
            log.touched = s.clock
            s.logs[id] = log
            let from = max(after, 0)
            // Bytes after `from` were dropped, or the log began again after `from`.
            let missed = from < log.lostThrough
            var data: [UInt8] = []
            var next = from
            for chunk in log.chunks where chunk.sequence > from {
                guard data.count + chunk.data.count <= limit else { break }
                data += chunk.data
                next = chunk.sequence
            }
            return Read(data: data, next: next, missed: missed)
        }
    }

    /// The bytes kept for `id`, for tests.
    func keptBytes(_ id: String) -> Int { state.withLock { $0.logs[id]?.bytes ?? 0 } }

    /// The number of containers whose log is kept, for tests.
    var logCount: Int { state.withLock { $0.logs.count } }
}

/// When the host asks the guest for containers (K5). Watching follows demand: the list is
/// watched while a client asked for it within `window`, a log while a client asked for it
/// within `window`. A watch that is on is sent again every `resend`, since the guest keeps
/// its frames until any host message comes and pauses them at 8 unconfirmed.
struct ContainerDemand {
    typealias Instant = ContinuousClock.Instant

    var window: Duration = .seconds(10)
    var resend: Duration = .seconds(2)

    private var listAsked: Instant?
    private var listSent: Instant?
    private var logAsked: [String: Instant] = [:]
    private var logSent: [String: Instant] = [:]

    init(window: Duration = .seconds(10), resend: Duration = .seconds(2)) {
        self.window = window
        self.resend = resend
    }

    /// A client asked for the list.
    mutating func askList(at now: Instant) {
        listAsked = now
    }

    /// A client asked for the log of `id`; the list is wanted too, since the guest follows
    /// only an id of the last list it sent. Past `ContainerLimits.logsWatched` the log asked
    /// for longest ago gives way.
    mutating func askLog(_ id: String, at now: Instant) {
        askList(at: now)
        logAsked[id] = now
        while logAsked.count > ContainerLimits.logsWatched,
            let oldest = logAsked.min(by: { $0.value < $1.value })?.key
        {
            logAsked[oldest] = nil
        }
    }

    /// The frames due at `now`. `listed` says which ids may get a log watch.
    mutating func due(at now: Instant, listed: (String) -> Bool) -> [HostControlMessage] {
        var frames: [HostControlMessage] = []
        let wantList = listAsked.map { now - $0 < window } ?? false
        if wantList {
            if listSent.map({ now - $0 >= resend }) ?? true {
                frames.append(.containerWatch(true))
                listSent = now
            }
        } else {
            listAsked = nil
            if listSent != nil {
                frames.append(.containerWatch(false))
                listSent = nil
            }
        }
        for id in Set(logAsked.keys).union(logSent.keys).sorted() {
            let want = wantList && logAsked[id].map { now - $0 < window } ?? false
            if want, listed(id) {
                if logSent[id].map({ now - $0 >= resend }) ?? true {
                    frames.append(.containerLogWatch(GuestContainerLogWatch(id: id, on: true)))
                    logSent[id] = now
                }
            } else {
                if !want { logAsked[id] = nil }
                if logSent[id] != nil {
                    frames.append(.containerLogWatch(GuestContainerLogWatch(id: id, on: false)))
                    logSent[id] = nil
                }
            }
        }
        return frames
    }

    /// The ids with a log watch on.
    var watchedLogs: Set<String> { Set(logSent.keys) }

    /// True when nothing is asked for and nothing is on: the ticker may stop.
    var idle: Bool {
        listAsked == nil && listSent == nil && logAsked.isEmpty && logSent.isEmpty
    }
}
