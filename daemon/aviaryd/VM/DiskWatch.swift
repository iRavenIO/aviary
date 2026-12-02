import AviaryKit
import AviaryTelemetry
import Foundation

/// Watches the free space of the data folder's volume (ADR 0007, "Disk full"). Below 2 GB
/// free, every running VM is paused and the pause is recorded.
///
/// Spec is silent on resuming. The VMs this watch paused resume once free space is back at the
/// run minimum of 5 GB (ADR 0007). The gap between 2 GB and 5 GB keeps a VM from being paused
/// and resumed again and again while the free space hovers near one limit. A VM the person
/// paused some other way is not resumed here.
public actor DiskWatch {
    /// Spec is silent: how often the free space is read. Every 10 seconds.
    public static let defaultInterval: Duration = .seconds(10)

    /// What one check did.
    public enum Outcome: Sendable, Equatable {
        /// Nothing to do.
        case fine
        /// Free space fell below 2 GB; these VMs were paused now.
        case paused([VMID])
        /// Free space is back at 5 GB; these VMs were resumed now.
        case resumed([VMID])
        /// The free space could not be read. Nothing was changed.
        case unreadable(String)
    }

    private let manager: VMManager
    private let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    private let clock: any TelemetryClock
    private let interval: Duration
    private var pausedForDisk = false

    /// - Parameters:
    ///   - freeBytes: the free bytes of the data folder's volume; `FreeSpace.freeBytes(at:)`
    ///     in the daemon, injected values in tests.
    public init(
        manager: VMManager,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        interval: Duration = DiskWatch.defaultInterval
    ) {
        self.manager = manager
        self.freeBytes = freeBytes
        self.clock = clock
        self.interval = interval
    }

    /// True while VMs stay paused because of the disk, or a resume after the disk recovered
    /// failed.
    public var isPaused: Bool { pausedForDisk }

    /// Reads the free space once and pauses or resumes the VMs.
    public func check() async -> Outcome {
        let free: UInt64
        do {
            free = try freeBytes()
        } catch {
            return .unreadable(error.message)
        }
        if FreeSpace.shouldPause(freeBytes: free) {
            pausedForDisk = true
            let paused = await manager.pauseAll(reason: FreeSpace.pauseMessage(freeBytes: free))
            return paused.isEmpty ? .fine : .paused(paused)
        }
        if pausedForDisk, free >= FreeSpace.runMinimumBytes {
            // Plan ruling T10: a failed resume is tried again; while one still failed, the
            // watch stays in its paused state, so the next check tries once more.
            let change = await manager.resumeAllRetrying(reason: .disk)
            pausedForDisk = !change.failed.isEmpty
            return change.changed.isEmpty ? .fine : .resumed(change.changed)
        }
        return .fine
    }

    /// Checks every `interval` until the task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            _ = await check()
            do {
                try await clock.sleep(for: interval)
            } catch {
                return
            }
        }
    }
}
