import AviaryKit
import Foundation

/// Whether the run list is open. The choice outlives a restart, as its sort does.
public enum RunListVisibility {
    /// The UserDefaults key that keeps the choice.
    public static let defaultsKey = "runListShown"

    /// The kept choice; open when none is stored.
    public static func stored(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    public static func store(_ shown: Bool, in defaults: UserDefaults) {
        defaults.set(shown, forKey: defaultsKey)
    }
}

/// How the run list is sorted.
public enum RunSort: String, CaseIterable, Sendable {
    case date, name, path

    /// The UserDefaults key that keeps the choice.
    public static let defaultsKey = "runListSort"

    /// The kept choice; date when none or an unknown value is stored.
    public static func stored(in defaults: UserDefaults) -> RunSort {
        defaults.string(forKey: defaultsKey).flatMap(RunSort.init(rawValue:)) ?? .date
    }

    /// Keeps the choice.
    public func store(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    /// The menu label.
    public var label: String {
        switch self {
        case .date: "Date"
        case .name: "Name"
        case .path: "Project path"
        }
    }
}

/// Orders and filters the run list: pinned runs form a section on top.
public enum RunListOrder {
    /// Splits `runs` into the pinned section and the rest, each in the order of `sort`. The
    /// query keeps runs whose id, title, agent or path contains it, ignoring case. Name
    /// sorts by title, else agent name; path by `cwd`. Ties fall back to newest first.
    public static func sections(_ runs: [RunSummary], sort: RunSort, query: String)
        -> (pinned: [RunSummary], others: [RunSummary])
    {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kept = runs.filter { run in
            if needle.isEmpty { return true }
            return [run.id, run.title ?? "", run.agentId, run.cwd].contains {
                $0.lowercased().contains(needle)
            }
        }
        let ordered = kept.sorted { a, b in
            switch sort {
            case .date: return Formatting.newestFirst(a, b)
            case .name: return before(name(a), name(b), a, b)
            case .path: return before(a.cwd, b.cwd, a, b)
            }
        }
        return (ordered.filter { $0.pinned == true }, ordered.filter { $0.pinned != true })
    }

    private static func name(_ run: RunSummary) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return run.agentId
    }

    private static func before(_ x: String, _ y: String, _ a: RunSummary, _ b: RunSummary) -> Bool {
        switch x.localizedCaseInsensitiveCompare(y) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return Formatting.newestFirst(a, b)
        }
    }
}
