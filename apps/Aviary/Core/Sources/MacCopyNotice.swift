import AviaryKit
import Foundation

/// The notice of a changed Mac copy on the run page (ruling L7 of the wave 12 plan of M5). It
/// says only that the Mac's folders changed after the run started; nothing reaches the VM.
public struct MacCopyNotice: Equatable, Sendable {
    /// The most paths the list shows.
    public static let maxShown = MacCopyChange.maxPaths

    /// How many files differ from the run's baseline and were not brought in: the ones changed
    /// on both sides and the ones the sync skipped.
    public let count: Int
    /// Up to `maxShown` full Mac paths of the files that are not conflicts, as plain text cut in
    /// the middle when long.
    public let paths: [String]
    /// How many files the run brought in from the Mac (next version plan, E6).
    public let synced: Int
    /// The Mac files changed on both sides, absolute. `Take the Mac's` sends one of them.
    public let conflicts: [String]
    /// True when the watcher's walk stopped at its entry limit, so some files were not checked
    /// (stage E review, S2).
    public let incomplete: Bool

    /// Nil when the notice says nothing: nothing differs, nothing was synced, no conflict, the
    /// walk was whole. Such a notice clears the line.
    public init?(change: MacCopyChange) {
        guard
            change.count > 0 || change.synced > 0 || !change.conflicts.isEmpty
                || change.incomplete
        else {
            return nil
        }
        synced = change.synced
        incomplete = change.incomplete
        conflicts = change.conflicts
        let known = Set(change.conflicts)
        let others = change.paths.map { Self.fullPath($0) }.filter { !known.contains($0) }
        count = max(0, change.count - change.conflicts.count)
        paths = others.prefix(Self.maxShown).map { RunSettingsText.middleCut($0) }
    }

    /// The newest notice of the run's events, or nil when there is none or the newest says
    /// nothing differs any more.
    public static func latest(in events: [Event]) -> MacCopyNotice? {
        var newest: (id: Int, change: MacCopyChange)?
        for event in events where newest.map({ event.id > $0.id }) ?? true {
            if let change = MacCopyChange(event: event) { newest = (event.id, change) }
        }
        return newest.flatMap { MacCopyNotice(change: $0.change) }
    }

    /// The files the list does not show.
    public var more: Int { max(0, count - paths.count) }

    public var line: String {
        "The Mac's copy changed after this run started: \(count) \(count == 1 ? "file" : "files")"
    }

    /// "Synced from the Mac: 3 files", or nil when nothing was brought in.
    public var syncedLine: String? {
        synced > 0 ? "Synced from the Mac: \(synced) \(synced == 1 ? "file" : "files")" : nil
    }

    /// Shown when the walk was cut at its limit.
    public static let incompleteText =
        "Some files were not checked: the project is too large to watch fully."

    /// `incompleteText`, or nil when every file was checked.
    public var incompleteLine: String? { incomplete ? Self.incompleteText : nil }

    public static let conflictsTitle = "Changed on both sides"
    public static let keepAgents = "Keep the agent's"
    public static let takeMacs = "Take the Mac's"

    /// "and M more" under the list, or nil when the list shows every file.
    public var moreLine: String? { more > 0 ? "and \(more) more" : nil }

    public static let showFiles = "Show the files"
    public static let hideFiles = "Hide the files"

    static func fullPath(_ path: MacCopyChange.Path) -> String {
        guard !path.path.isEmpty else { return path.folder }
        return path.folder.hasSuffix("/")
            ? path.folder + path.path : path.folder + "/" + path.path
    }
}
