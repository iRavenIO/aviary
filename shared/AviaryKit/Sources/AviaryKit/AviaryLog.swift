import Foundation
import os

/// One place for Aviary's system log (logging plan, `docs/plans/logging-plan.md`).
///
/// Every part logs under the subsystem `com.iraven.aviary`, with a category per area. A change
/// is a `notice` line, so it stays in the log; a read that worked is a `debug` line; a failure
/// is an `error` line. No line holds a secret, a credential, a file's content or a file name
/// (ruling L11); a run id, a host, a mode and an error's own sentence are allowed.
public enum AviaryLog {
    public static let subsystem = "com.iraven.aviary"

    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    /// The daemon calls that only read. Every other call changes something and is a notice.
    public static let readCalls: Set<String> = [
        "hello", "effectiveConfig", "readConfigFile", "validateConfig", "attachRun", "listRuns",
        "getRun", "listImages", "imageList", "imageStatus", "listBuilds", "readBuildLog",
        "listCredentials", "runPolicy", "runSettings", "changeSets", "changeSet", "fileDiff",
        "fileHistory",
        "fileVersionDiff", "runDiskUse", "events", "eventBlob", "allEvents", "networkHosts",
        "networkCoverage", "adviceRecords", "signInWays", "contextFiles", "readContextFile",
        "listCustomImages", "imageSessionStatus", "mcpServers", "memoryOverview",
        "readMemoryFile", "memoryLinks", "memoryProposals", "runProgress",
    ]

    /// `setNetworkMode(request:reply:)` becomes `setNetworkMode`.
    public static func callName(_ function: String) -> String {
        String(function.prefix { $0 != "(" })
    }

    public static func isRead(_ name: String) -> Bool { readCalls.contains(name) }

    /// Milliseconds since `start`, for the outcome line.
    public static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000)
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    /// One outcome line for a call: `side` is "app" or "daemon".
    public static func outcome(
        _ log: Logger, side: String, call: String, ms: Int, error: AviaryError?
    ) {
        if let error {
            log.error(
                "\(side, privacy: .public) \(call, privacy: .public) refused \(error.code.rawValue, privacy: .public) \(ms, privacy: .public) ms: \(error.message, privacy: .public)"
            )
        } else if isRead(call) {
            log.debug(
                "\(side, privacy: .public) \(call, privacy: .public) ok \(ms, privacy: .public) ms")
        } else {
            log.notice(
                "\(side, privacy: .public) \(call, privacy: .public) ok \(ms, privacy: .public) ms")
        }
    }
}
