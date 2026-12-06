import AviaryKit

/// The runs one chain of resumes holds (amendment C60): a run, the run that resumed it, the run
/// that resumed that one, and so on. The run list shows one row per chain.
public struct RunChain: Equatable, Sendable {
    /// The chain's runs, newest first. Never empty.
    public let runs: [RunSummary]

    /// The newest run: the one the row shows and opens.
    public var newest: RunSummary { runs[0] }

    /// How many runs the chain holds.
    public var count: Int { runs.count }

    /// The runs before the newest one, newest first.
    public var older: [RunSummary] { Array(runs.dropFirst()) }

    /// The ids of every run of the chain.
    public var ids: Set<String> { Set(runs.map(\.id)) }
}

/// Groups listed runs into chains by `resumeOf` (amendment C60). Only the list is read: the
/// stored runs do not change.
public enum RunChains {
    /// The chains of `runs`, newest chain first. A run whose `resumeOf` names a run that is not
    /// listed (deleted, or an older daemon) starts a chain of its own. Two runs that resumed the
    /// same run join one chain. A cycle of `resumeOf` values ends: runs are joined by set
    /// union, never by walking the links.
    public static func group(_ runs: [RunSummary]) -> [RunChain] {
        var index: [String: Int] = [:]
        for (position, run) in runs.enumerated() where index[run.id] == nil {
            index[run.id] = position
        }
        var parent = Array(runs.indices)
        func root(_ start: Int) -> Int {
            var top = start
            while parent[top] != top { top = parent[top] }
            var step = start
            while parent[step] != top {
                let next = parent[step]
                parent[step] = top
                step = next
            }
            return top
        }
        for (position, run) in runs.enumerated() {
            guard let earlier = run.resumeOf, let other = index[earlier] else { continue }
            let a = root(position)
            let b = root(other)
            if a != b { parent[a] = b }
        }
        var members: [Int: [RunSummary]] = [:]
        for position in runs.indices { members[root(position), default: []].append(runs[position]) }
        return members.values
            .map { RunChain(runs: $0.sorted(by: Formatting.newestFirst)) }
            .sorted { Formatting.newestFirst($0.newest, $1.newest) }
    }

    /// The chain that holds the run `id`, or nil when it is not listed.
    public static func chain(containing id: String, in runs: [RunSummary]) -> RunChain? {
        group(runs).first { chain in chain.runs.contains { $0.id == id } }
    }
}
