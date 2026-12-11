import AviaryKit
import Foundation

/// Keeps the Mac sync of a run (next version plan, E4) from writing while the change service
/// writes that run's project or baseline: an apply, an Undo or the Finish of an interrupted
/// apply (stage E review, S1).
///
/// The change service holds the gate from before its first project write until its baseline
/// move ends. The watcher takes a ticket before it reads the three sides of a path and writes
/// only when the gate is open and no hold began since that ticket, so a step planned on a
/// half-written state is never carried out. A path it could not write is evaluated again at
/// the next pass. A hold returns once a sync write already in progress has ended.
public final class MacSyncGate: @unchecked Sendable {
    private let condition = NSCondition()
    // Touched under `condition` only.
    private var holds: [RunID: Int] = [:]
    private var epochs: [RunID: UInt64] = [:]
    private var writing: Set<RunID> = []
    /// Runs with a `take` in progress (next version plan, E6, `takeMacVersion`).
    private var taking: Set<RunID> = []

    public init() {}

    /// Closes the gate for `run`; returns once no sync write of the run is in progress. Every
    /// call needs one `release`. Blocks, so call it off an actor.
    public func hold(_ run: RunID) {
        condition.lock()
        defer { condition.unlock() }
        holds[run, default: 0] += 1
        epochs[run, default: 0] &+= 1
        while writing.contains(run) || taking.contains(run) { condition.wait() }
    }

    /// Ends one `hold`.
    public func release(_ run: RunID) {
        condition.lock()
        defer { condition.unlock() }
        let left = (holds[run] ?? 1) - 1
        holds[run] = left > 0 ? left : nil
        epochs[run, default: 0] &+= 1
        condition.broadcast()
    }

    /// True while a hold of `run` is in progress.
    public func isHeld(_ run: RunID) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return holds[run] != nil
    }

    /// The ticket of a path about to be planned, or nil while the gate is held.
    func ticket(_ run: RunID) -> UInt64? {
        condition.lock()
        defer { condition.unlock() }
        return holds[run] == nil && !taking.contains(run) ? epochs[run, default: 0] : nil
    }

    /// Runs `body` when the gate is open and no hold began since `ticket`; nil otherwise, with
    /// nothing run. A hold that comes meanwhile waits for `body` to end.
    func write<T>(_ run: RunID, ticket: UInt64, _ body: () throws -> T) rethrows -> T? {
        condition.lock()
        guard holds[run] == nil, !taking.contains(run), epochs[run, default: 0] == ticket else {
            condition.unlock()
            return nil
        }
        writing.insert(run)
        condition.unlock()
        defer {
            condition.lock()
            writing.remove(run)
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }

    /// Runs `body`, the forced write of `takeMacVersion`, alone: no hold, no sync write and no
    /// other take of `run` runs meanwhile. It waits for a sync write or a take in progress, and
    /// returns nil with nothing run while a hold (an apply, an Undo, a Finish) is in progress.
    /// A ticket taken before it can no longer write. Blocks, so call it off an actor.
    func take<T>(_ run: RunID, _ body: () throws -> T) rethrows -> T? {
        condition.lock()
        while holds[run] == nil, writing.contains(run) || taking.contains(run) {
            condition.wait()
        }
        guard holds[run] == nil else {
            condition.unlock()
            return nil
        }
        taking.insert(run)
        epochs[run, default: 0] &+= 1
        condition.unlock()
        defer {
            condition.lock()
            taking.remove(run)
            epochs[run, default: 0] &+= 1
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }
}
