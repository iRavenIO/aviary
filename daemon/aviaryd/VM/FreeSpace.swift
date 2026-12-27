import AviaryKit
import Darwin
import Foundation
import Synchronization

/// What the free space of the data folder's volume allows ("Disk full").
///
/// The three limits are starting values, not configuration keys.
public enum FreeSpace {
    /// One GiB. Spec is silent on whether "GB" is decimal or binary; binary asks for more free
    /// space, so it is the safer reading.
    public static let gigabyte: UInt64 = 1 << 30

    /// A base image's target real disk use: 8 GB.
    public static let baseImageTargetBytes: UInt64 = 8 * gigabyte
    /// Room kept free beyond a build's target: 5 GB.
    public static let buildMarginBytes: UInt64 = 5 * gigabyte
    /// No build starts below the target plus the margin: 13 GB.
    public static let buildMinimumBytes: UInt64 = baseImageTargetBytes + buildMarginBytes
    /// No run starts below 5 GB.
    public static let runMinimumBytes: UInt64 = 5 * gigabyte
    /// Running VMs are paused below 2 GB.
    public static let pauseBelowBytes: UInt64 = 2 * gigabyte

    /// The two marks as the effective Global configuration sets them (`vm.freeSpaceStartGB`,
    /// `vm.freeSpacePauseGB`). They can only be raised: the values
    /// above are the floor. The daemon sets them once at its start; until then, and
    /// in every test, they are the floor.
    private static let marks = Mutex<(start: UInt64, pause: UInt64)>(
        (runMinimumBytes, pauseBelowBytes))

    /// Sets the marks from `startGB` and `pauseGB`. A value below the floor, or a start below
    /// the pause mark, is raised to it.
    public static func configure(startGB: Int, pauseGB: Int) {
        let pause = max(UInt64(max(pauseGB, 0)) * gigabyte, pauseBelowBytes)
        let start = max(UInt64(max(startGB, 0)) * gigabyte, runMinimumBytes, pause)
        marks.withLock { $0 = (start, pause) }
    }

    /// No run starts below this: 5 GB, or the configured higher mark.
    public static var startMarkBytes: UInt64 { marks.withLock { $0.start } }
    /// Running VMs are paused below this: 2 GB, or the configured higher mark.
    public static var pauseMarkBytes: UInt64 { marks.withLock { $0.pause } }

    /// What the person can delete to get room back. Every refusal carries this text.
    public static let whatToDelete =
        "To free space, delete image versions you no longer use, VMs kept for inspection, "
        + "or files outside Aviary."

    /// The free bytes on the volume that holds `folder`. It uses `statfs(2)`, so space the system
    /// could purge is not counted.
    public static func freeBytes(at folder: URL) throws(AviaryError) -> UInt64 {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else {
            let reason = String(cString: strerror(errno))
            throw AviaryError(
                .internal,
                message: "Could not read the free space of \(folder.lastPathComponent): \(reason).")
        }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    /// Refuses a build when `free` is below 13 GB (the target plus 5 GB).
    public static func checkBuild(freeBytes free: UInt64) throws(AviaryError) {
        guard free >= buildMinimumBytes else {
            throw refusal("A build needs", needed: buildMinimumBytes, free: free)
        }
    }

    /// Refuses a run when `free` is below 5 GB.
    public static func checkRun(freeBytes free: UInt64) throws(AviaryError) {
        let needed = startMarkBytes
        guard free >= needed else {
            throw refusal("A run needs", needed: needed, free: free)
        }
    }

    /// True when running VMs must be paused: `free` is below 2 GB.
    public static func shouldPause(freeBytes free: UInt64) -> Bool {
        free < pauseMarkBytes
    }

    /// The message shown when running VMs are paused. It says what can be deleted.
    public static func pauseMessage(freeBytes free: UInt64) -> String {
        "Running VMs are paused because only \(describe(free)) is free. \(whatToDelete)"
    }

    private static func refusal(_ lead: String, needed: UInt64, free: UInt64) -> AviaryError {
        AviaryError(
            .capacity,
            message: "\(lead) at least \(describe(needed)) free, and only \(describe(free)) is "
                + "free. \(whatToDelete)")
    }

    /// Bytes as GB with one decimal, for messages.
    static func describe(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(gigabyte))
    }
}
