import AviaryKit
import Foundation

/// The words of the request panel and of the notification (shared folder plan, W7). Pure, so
/// a test can check them without a window or a notification.
public enum AccessRequestPanelText {
    /// Shown for a fact the app does not have.
    public static let unknown = "unknown"

    /// The agent's name from its id; an empty or missing id is "unknown".
    public static func agentName(_ run: RunSummary?) -> String {
        guard let id = run?.agentId, !id.isEmpty else { return unknown }
        return SessionSettingsText.agentName(id: id) ?? id
    }

    /// The project folder of the run, or "unknown".
    public static func projectPath(_ run: RunSummary?) -> String {
        guard let path = run?.cwd, !path.isEmpty else { return unknown }
        return path
    }

    /// The run's name: the name the person gave it, else "<agent> run in <project>".
    public static func runName(_ run: RunSummary?, runId: String) -> String {
        guard let run else { return "Run \(runId)" }
        if let title = run.title, !title.isEmpty { return title }
        return "\(agentName(run)) run in \(run.projectId)"
    }

    /// The kind as words.
    public static func kindWords(_ kind: AccessRequestKind) -> String {
        if kind == .host { return "Network host" }
        if kind == .port { return "Network port" }
        if kind == .folder { return "Folder" }
        if kind == .root { return "Root command" }
        if kind == .ssh { return "SSH key" }
        return kind.rawValue.prefix(1).uppercased() + kind.rawValue.dropFirst()
    }

    /// The target: host and port, a path, the command for root, the key's comment for ssh.
    public static func target(_ request: AccessRequest) -> String {
        if request.kind == .root { return request.reason ?? "" }
        guard let port = request.port else { return request.target }
        return "\(request.target):\(port)"
    }

    /// True for the Desktop run's request to change files in a folder (desktop SSH plan, 9.4):
    /// a `path` request whose target is an absolute folder. Other path requests name a relative
    /// protected path.
    public static func isDesktopFolder(_ request: AccessRequest) -> Bool {
        request.kind == .path && request.target.hasPrefix("/")
    }

    /// The sentence of a Desktop folder request.
    public static func desktopFolderLine(_ request: AccessRequest) -> String {
        "Claude Desktop wants to change files in \(request.target)."
    }

    /// What stays true when the person allows it.
    public static let desktopFolderNote = "Other folders stay read-only."

    /// The title line of the notification: run, kind and target. A Desktop folder request says
    /// its sentence instead.
    public static func notificationTitle(_ request: AccessRequest, run: RunSummary?) -> String {
        if isDesktopFolder(request) { return desktopFolderLine(request) }
        let name = runName(run, runId: request.runId)
        return "\(name): \(kindWords(request.kind).lowercased()) \(target(request))"
    }

    /// The button text of an answer to `request`: the third button of a Desktop folder request is
    /// Always, not "This project" (the folder is kept for every Desktop run).
    public static func answerTitle(_ answer: AccessAnswer, for request: AccessRequest) -> String {
        if isDesktopFolder(request), answer == .project { return "Always" }
        return answerTitle(answer)
    }

    /// The button text of an answer.
    public static func answerTitle(_ answer: AccessAnswer) -> String {
        switch answer {
        case .deny: "Deny"
        case .once: "Once"
        case .session: "This session"
        case .project: "This project"
        }
    }
}

/// The ids of the requests the person was already told about. A request is "new" once.
public struct AccessSeenSet: Sendable, Equatable {
    private var seen: Set<String> = []

    public init() {}

    /// Returns the open requests not seen before, oldest first, and marks them seen. Ids that
    /// are no longer open are forgotten, so the set cannot grow.
    public mutating func fresh(_ open: [AccessRequest]) -> [AccessRequest] {
        let ids = Set(open.map(\.id))
        let new = open.filter { !seen.contains($0.id) }
        seen = seen.intersection(ids).union(ids)
        return new.sorted { ($0.raisedAt, $0.id) < ($1.raisedAt, $1.id) }
    }
}

/// The notification categories: one per set of answers (shared folder plan, W7).
public enum AccessNotificationCategories {
    public static let prefix = "aviary.access."

    /// What a notification may offer. A root command is never allowed from a banner, since the
    /// banner can cut the command: it offers Deny only and the panel holds the rest.
    public static func answers(for request: AccessRequest) -> [AccessAnswer] {
        request.kind == .root ? [.deny] : request.answers
    }

    /// The category of a Desktop folder request: its third action is titled Always.
    public static let desktopFolderID = prefix + "desktop-folder"

    /// The category id for a set of answers, for example `aviary.access.deny-once-session`.
    public static func id(for answers: [AccessAnswer]) -> String {
        prefix + answers.map(\.rawValue).joined(separator: "-")
    }

    public static func id(for request: AccessRequest) -> String {
        if AccessRequestPanelText.isDesktopFolder(request) { return desktopFolderID }
        return id(for: answers(for: request))
    }

    /// Every answer set a request can produce, in a stable order, for registering the categories.
    public static var allAnswerSets: [[AccessAnswer]] {
        var sets: [[AccessAnswer]] = [[.deny]]
        for kind in AccessRequestKind.allCases where kind != .root && !sets.contains(kind.answers) {
            sets.append(kind.answers)
        }
        return sets
    }
}
