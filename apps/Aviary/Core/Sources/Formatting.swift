import AviaryKit
import Foundation

/// The chips of the Runs page (plan M6 ruling S11).
public enum RunFilter: String, Sendable, CaseIterable, Identifiable {
    case all, active, completed, failed

    /// The id for `ForEach`.
    public var id: String { rawValue }

    /// The chip's title.
    public var title: String {
        switch self {
        case .all: return "All"
        case .active: return "Active"
        case .completed: return "Completed"
        case .failed: return "Failed"
        }
    }

    /// Whether a run in `state` passes this chip.
    /// Spec is silent: Failed also holds Interrupted, because the page has no chip for it.
    public func includes(_ state: RunState) -> Bool {
        switch self {
        case .all: return true
        case .active: return Formatting.isActive(state)
        case .completed: return state == .completed
        case .failed: return state == .failed || state == .interrupted
        }
    }
}

/// Pure text and list helpers for the pages. No clock, no file system, no locale surprises.
public enum Formatting {
    /// Whether a run in `state` counts as active (queued, starting, running or paused).
    public static func isActive(_ state: RunState) -> Bool {
        switch state {
        case .queued, .starting, .running, .paused: return true
        case .completed, .failed, .interrupted: return false
        }
    }

    /// A duration as "42 s", "5 min 12 s" or "1 h 05 min". Negative values show as zero.
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min \(total % 60) s" }
        let minutes = (total % 3600) / 60
        return "\(total / 3600) h " + (minutes < 10 ? "0" : "") + "\(minutes) min"
    }

    /// The time a run took: start to end, or start to `now` while it lives. Nil without a start.
    public static func runDuration(_ run: RunSummary, now: Date) -> String? {
        guard let start = run.startedAt else { return nil }
        let end = run.endedAt.map(date(from:)) ?? now
        return duration(end.timeIntervalSince(date(from: start)))
    }

    /// A byte count in binary units: "512 B", "1.5 MiB", "12 GiB". One decimal below 10.
    public static func byteSize(_ bytes: Int64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(max(0, bytes))
        var index = 0
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 { return "\(Int(value)) B" }
        let text =
            value < 10
            ? String(format: "%.1f", value) : String(format: "%.0f", value)
        return "\(text) \(units[index])"
    }

    /// The first 12 characters of a digest, without a leading `sha256:`.
    public static func shortDigest(_ digest: String) -> String {
        let bare = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)) : digest
        return String(bare.prefix(12))
    }

    /// The path with `~` in place of the home folder.
    public static func tildePath(_ path: String, home: URL) -> String {
        let homePath = home.path
        if path == homePath { return "~" }
        return path.hasPrefix(homePath + "/") ? "~" + path.dropFirst(homePath.count) : path
    }

    /// The date of a stored timestamp.
    public static func date(from micros: EpochMicroseconds) -> Date {
        Date(timeIntervalSince1970: Double(micros) / 1_000_000)
    }

    /// "2026-12-02 14:03" in the given zone. Spec is silent: the format; this one sorts and
    /// does not depend on the user's locale.
    public static func timestamp(_ micros: EpochMicroseconds, timeZone: TimeZone = .current)
        -> String
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date(from: micros))
    }

    /// The runs that pass the chip and the search text, newest first. The search matches the run
    /// id and the working folder, ignoring case; an empty search matches all.
    public static func visibleRuns(_ runs: [RunSummary], filter: RunFilter, search: String)
        -> [RunSummary]
    {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return runs.filter { run in
            guard filter.includes(run.state) else { return false }
            if needle.isEmpty { return true }
            return run.id.lowercased().contains(needle) || run.cwd.lowercased().contains(needle)
        }.sorted { newestFirst($0, $1) }
    }

    /// Newest first. A run without a start (queued) is newest; ties break by id, descending.
    static func newestFirst(_ a: RunSummary, _ b: RunSummary) -> Bool {
        let x = a.startedAt ?? Int64.max
        let y = b.startedAt ?? Int64.max
        return x != y ? x > y : a.id > b.id
    }
}
