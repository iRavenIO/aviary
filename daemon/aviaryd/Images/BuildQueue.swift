import AviaryKit
import Foundation

/// The build queue of spec 8.4 step 2: builds run one at a time by default
/// (`images.concurrentBuilds`, 1), apart from runs, first in, first out.
///
/// The queue hands out slots and nothing else. Memory is the VM manager's: a build VM asks the
/// shared memory budget for the Small profile (amendment B7) when it starts, so a build counts
/// against the budget like any VM and waits there, first in, first out, when memory is short.
///
/// Concurrent builds are not in v1 (ADR 0006, Images row), so the daemon makes the queue with
/// one slot. The count stays a parameter for M2.
public actor BuildQueue {
    /// The slots: `images.concurrentBuilds`.
    public nonisolated let slots: Int

    private var running = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextID = 0

    public init(slots: Int = 1) {
        self.slots = max(1, slots)
    }

    /// Builds holding a slot.
    public var runningCount: Int { running }

    /// Builds waiting for a slot.
    public var waitingCount: Int { waiters.count }

    /// Waits for a slot, first in, first out. Returns false, holding no slot, when the task is
    /// cancelled while it waits. A caller that got true must call `release()` once.
    public func acquire() async -> Bool {
        if waiters.isEmpty, running < slots {
            running += 1
            return true
        }
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Gives a slot back. The first waiter gets it.
    public func release() {
        guard running > 0 else { return }
        running -= 1
        grant()
    }

    private func grant() {
        while running < slots, !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            running += 1
            waiter.continuation.resume(returning: true)
        }
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }
}
