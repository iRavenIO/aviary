import AviaryKit
import Darwin
import Foundation

/// What the free space of the data folder's volume allows (ADR 0007, "Disk full").
///
/// The three limits are starting values, not configuration keys (ADR 0007).
public enum FreeSpace {
    /// One GiB. Spec is silent on whether "GB" is decimal or binary; binary asks for more free
    /// space, so it is the safer reading.
    public static let gigabyte: UInt64 = 1 << 30

    /// A base image's target real disk use: 8 GB (spec 8.3, L3274).
    public static let baseImageTargetBytes: UInt64 = 8 * gigabyte
    /// Room kept free beyond a build's target: 5 GB (ADR 0007).
    public static let buildMarginBytes: UInt64 = 5 * gigabyte
    /// No build starts below the target plus the margin: 13 GB.
    public static let buildMinimumBytes: UInt64 = baseImageTargetBytes + buildMarginBytes
    /// No run starts below 5 GB.
    public static let runMinimumBytes: UInt64 = 5 * gigabyte
    /// Running VMs are paused below 2 GB.
    public static let pauseBelowBytes: UInt64 = 2 * gigabyte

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

    /// Refuses a build when `free` is below 13 GB (spec 8.3 target plus 5 GB).
    public static func checkBuild(freeBytes free: UInt64) throws(AviaryError) {
        guard free >= buildMinimumBytes else {
            throw refusal("A build needs", needed: buildMinimumBytes, free: free)
        }
    }

    /// Refuses a run when `free` is below 5 GB.
    public static func checkRun(freeBytes free: UInt64) throws(AviaryError) {
        guard free >= runMinimumBytes else {
            throw refusal("A run needs", needed: runMinimumBytes, free: free)
        }
    }

    /// True when running VMs must be paused: `free` is below 2 GB.
    public static func shouldPause(freeBytes free: UInt64) -> Bool {
        free < pauseBelowBytes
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
