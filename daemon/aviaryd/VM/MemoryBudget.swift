import AviaryKit
import Foundation

/// Memory that one VM holds from the budget until it is released.
public struct MemoryReservation: Sendable, Hashable {
    public let id: Int
    public let bytes: UInt64
}

/// What `MemoryBudget.check` found: whether a size fits now and how much is free.
public struct MemoryCheck: Sendable, Equatable {
    /// The bytes asked about.
    public let bytes: UInt64
    /// The bytes not held now.
    public let freeBytes: UInt64
    /// True when a reservation of `bytes` would be granted at once.
    public let fits: Bool

    public init(bytes: UInt64, freeBytes: UInt64, fits: Bool) {
        self.bytes = bytes
        self.freeBytes = freeBytes
        self.fits = fits
    }

    /// `bytes` in GB, as the budget's messages write it ("4.0 GB").
    public static func describe(_ bytes: UInt64) -> String { MemoryBudget.describe(bytes) }
}

/// The memory budget of spec 8.11: the allocated memory of running, warm and build VMs together
/// stays within 75% of physical memory by default. Requests beyond it wait, first in, first
/// out.
///
/// First in, first out is strict: a small request never overtakes a larger one that waits
/// before it, so a large build cannot be held back for ever by a stream of small runs.
public actor MemoryBudget {
    /// Spec 8.11: 75% of physical memory.
    public static let defaultFraction = 0.75

    /// The whole budget in bytes.
    public nonisolated let totalBytes: UInt64

    private struct Waiter {
        var id: Int
        var bytes: UInt64
        var continuation: CheckedContinuation<Result<MemoryReservation, AviaryError>, Never>
    }

    private var reserved: [Int: UInt64] = [:]
    private var waiters: [Waiter] = []
    private var cancelled: Set<Int> = []
    private var nextID = 0

    /// A budget of `totalBytes`.
    public init(totalBytes: UInt64) {
        self.totalBytes = totalBytes
    }

    /// A budget of `fraction` of `physicalMemory`, the Mac's memory by default.
    public init(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        fraction: Double = MemoryBudget.defaultFraction
    ) {
        self.init(totalBytes: UInt64(Double(physicalMemory) * fraction))
    }

    /// The bytes held by reservations now.
    public var reservedBytes: UInt64 { reserved.values.reduce(0, +) }

    /// The bytes not held now.
    public var availableBytes: UInt64 { totalBytes - min(reservedBytes, totalBytes) }

    /// The number of requests that wait.
    public var waitingCount: Int { waiters.count }

    /// Whether `bytes` would be granted now, without waiting, and how many bytes are free. Read
    /// only: it reserves nothing. A request never overtakes one that waits, so nothing fits
    /// while another request waits.
    public func check(_ bytes: UInt64) -> MemoryCheck {
        MemoryCheck(bytes: bytes, freeBytes: availableBytes, fits: waiters.isEmpty && fits(bytes))
    }

    /// Reserves `bytes`. Waits, first in, first out, while the budget cannot hold them; calls
    /// `onWait` once when the request has to wait, so the caller can say why it is queued.
    ///
    /// Spec is silent: a request larger than the whole budget could never start, so it is
    /// refused at once instead of waiting for ever. Throws when the task is cancelled while it
    /// waits.
    public func reserve(
        _ bytes: UInt64, onWait: @Sendable () -> Void = {}
    ) async throws(AviaryError) -> MemoryReservation {
        guard bytes <= totalBytes else {
            throw AviaryError(
                .capacity,
                message: "The VM needs \(Self.describe(bytes)) of memory, more than the whole "
                    + "budget of \(Self.describe(totalBytes)) (75% of this Mac's memory). Choose "
                    + "a smaller profile or fewer GB in run.vm.memory.")
        }
        let id = nextID
        nextID += 1
        if waiters.isEmpty, fits(bytes) {
            reserved[id] = bytes
            return MemoryReservation(id: id, bytes: bytes)
        }
        onWait()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<MemoryReservation, AviaryError>, Never>)
                in
                if cancelled.remove(id) != nil {
                    continuation.resume(returning: .failure(Self.cancelledError))
                } else {
                    waiters.append(Waiter(id: id, bytes: bytes, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        return try result.get()
    }

    /// Returns a reservation's bytes to the budget and lets waiting requests in. Releasing a
    /// reservation twice does nothing.
    public func release(_ reservation: MemoryReservation) {
        guard reserved.removeValue(forKey: reservation.id) != nil else { return }
        grantWaiters()
    }

    // MARK: Helpers

    private func fits(_ bytes: UInt64) -> Bool {
        bytes <= availableBytes
    }

    private func grantWaiters() {
        while let first = waiters.first, fits(first.bytes) {
            waiters.removeFirst()
            reserved[first.id] = first.bytes
            first.continuation.resume(
                returning: .success(MemoryReservation(id: first.id, bytes: first.bytes)))
        }
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            // The cancel came before the request joined the queue, or after it was granted.
            if reserved[id] == nil { cancelled.insert(id) }
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: .failure(Self.cancelledError))
        // The head of the queue may have changed, so the next request may fit now.
        grantWaiters()
    }

    private static let cancelledError = AviaryError(
        .invalidState, message: "The wait for VM memory was cancelled.")

    static func describe(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
    }
}
