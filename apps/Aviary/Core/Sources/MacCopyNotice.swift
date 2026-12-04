import AviaryKit
import Foundation

/// The notice of a changed Mac copy on the run page (ruling L7 of the wave 12 plan of M5). It
/// says only that the Mac's folders changed after the run started; nothing reaches the VM.
public struct MacCopyNotice: Equatable, Sendable {
    /// The most paths the list shows.
    public static let maxShown = MacCopyChange.maxPaths

    /// How many files differ from the run's baseline.
    public let count: Int
    /// Up to `maxShown` full Mac paths, as plain text cut in the middle when long.
    public let paths: [String]

    /// Nil when the notice says nothing changed (count 0): such a notice clears the line.
    public init?(change: MacCopyChange) {
        guard change.count > 0 else { return nil }
        count = change.count
        paths = change.paths.prefix(Self.maxShown).map {
            RunSettingsText.middleCut(Self.fullPath($0))
        }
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
