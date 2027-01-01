import AviaryKit
import Foundation

/// The words of the request panel and of the notification. Pure, so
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
        return RunNaming.name(run, agent: agentName(run))
    }

    /// The kind as words.
    public static func kindWords(_ kind: AccessRequestKind) -> String {
        if kind == .host { return "Network host" }
        if kind == .port { return "Network port" }
        if kind == .folder { return "Folder" }
        if kind == .root { return "Root command" }
        if kind == .ssh { return "SSH key" }
        if kind == .key { return "Stored key" }
        return kind.rawValue.prefix(1).uppercased() + kind.rawValue.dropFirst()
    }

    /// The target: host and port, a path, the command for root, the key's comment for ssh. It
    /// comes from outside, so characters that turn the text round or begin a line are escapes.
    public static func target(_ request: AccessRequest) -> String {
        if request.kind == .root { return visible(request.reason ?? "") }
        if request.kind == .ssh { return sshKey(request) }
        guard let port = request.port else { return visible(request.target) }
        return "\(visible(request.target)):\(port)"
    }

    /// Letters and signs that draw nothing, though Unicode counts them as letters or signs: the
    /// Hangul fillers and the empty Braille pattern.
    private static let blanks: Set<UInt32> = [0x115F, 0x1160, 0x2800, 0x3164, 0xFFA0]

    /// `text` with every character that turns the text round, begins a line or draws nothing as a
    /// visible escape such as `\u{202E}`: the Unicode categories Cc, Cf, Zl and Zp, every space but
    /// the plain one, and `blanks`. Nothing is cut, so what a person allows is shown
    /// whole.
    public static func visible(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            let hidden =
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: true
                case .spaceSeparator: scalar != " "
                default: blanks.contains(scalar.value)
                }
            if hidden {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The agent's reason as it is shown, or nil when it gave none: one line of at most
    /// `AccessRequest.maxReasonBytes` bytes. The daemon cleaned it already; to clean it again
    /// changes nothing.
    public static func reason(_ request: AccessRequest) -> String? {
        AccessRequest.cleanReason(request.reason).map(visible)
    }

    /// Stands before every reason, so nobody takes the agent's words for Aviary's.
    public static let reasonLabel = "The agent says:"
    public static let noReason = "No reason given."

    // MARK: The answers

    /// True for a request that only a click may answer: root, the SSH key and a stored key. No
    /// press of a key gives it
    /// and no answer is the main one.
    public static func isClickOnly(_ request: AccessRequest) -> Bool {
        request.kind == .root || request.kind == .ssh || request.kind == .key
    }

    /// The one answer that is the main button and may have Return: "once", the least that can be
    /// allowed. Nil for a request that only a click answers, and when "once" is not offered (by
    /// its kind or by the policy). A wider answer never takes its place.
    public static func mainAnswer(_ request: AccessRequest) -> AccessAnswer? {
        !isClickOnly(request) && request.answers.contains(.once) ? .once : nil
    }

    // MARK: Root

    /// What each answer really gives.
    public static let rootHelp =
        "Allow once lets the agent run exactly this command as root, one time. A command run as "
        + "root can change anything in the VM, so even once can't be taken back. "
        + "Allow for this session gives full root until the run ends, including the power to "
        + "change the agent's own settings in the VM. The network stays controlled on the Mac."

    /// Re-review R-S1: shown when the guest found that the command runs a shell or interpreter,
    /// or names a path the agent can change.
    public static let fullRootWarning =
        "This command runs a file the agent can change, so allowing it gives the agent full root."

    public static let rootCutHelp =
        "The command is too long to show whole, so it can't be allowed once."

    /// The warning line for a request, or nil when it has none. The dialog and the panel show it.
    public static func warning(_ request: AccessRequest) -> String? {
        request.givesFullRoot ? fullRootWarning : nil
    }

    /// What the answers to root and to the SSH key give, and why "once" is missing for a cut
    /// command. The dialog and the panel show it. Nil for the other kinds.
    public static func help(_ request: AccessRequest) -> String? {
        if request.kind == .ssh { return sshHelp }
        if request.kind == .key { return keyHelp }
        guard request.kind == .root else { return nil }
        return request.reasonIsCut ? rootCutHelp + " " + rootHelp : rootHelp
    }

    // MARK: SSH key

    public static let sshTitle = "The agent asks to use your SSH key"
    public static let sshHelp =
        "The key stays on this Mac. Aviary asks your SSH agent to sign this sign-in. Signed in, "
        + "the agent can do on the server what this key may do, such as pushing code."
    /// The key's comment or fingerprint. It comes from outside, so it is cleaned again here:
    /// bidirectional and zero-width characters show as visible escapes.
    public static func sshKey(_ request: AccessRequest) -> String {
        AccessRequest.cleanReason(request.target).map(visible) ?? unknown
    }

    /// The server with the key's fingerprint and the user, cleaned the same way.
    public static func sshServer(_ request: AccessRequest) -> String {
        AccessRequest.cleanReason(request.reason).map(visible) ?? unknown
    }

    /// What the reason of an ssh request names. It names exactly one server.
    public struct SSHServer: Equatable, Sendable {
        public var host: String
        public var fingerprint: String
        /// Nil for `git`, which the daemon does not name.
        public var user: String?

        public init(host: String, fingerprint: String, user: String? = nil) {
            self.host = host
            self.fingerprint = fingerprint
            self.user = user
        }
    }

    /// Reads `<host> (SHA256:<43 characters>)`, plus `, user <name>` for a user other than
    /// git. Nil for any other text, which is then shown whole.
    public static func parseSSHServer(_ reason: String) -> SSHServer? {
        let pattern =
            /([A-Za-z0-9._\-]{1,253}) \((SHA256:[A-Za-z0-9+\/]{43})\)(?:, user ([ -~]+))?/
        guard let match = reason.wholeMatch(of: pattern) else { return nil }
        return SSHServer(
            host: String(match.1), fingerprint: String(match.2),
            user: match.3.map { String($0) })
    }

    /// One row of an ssh request.
    public struct SSHRow: Equatable, Sendable, Identifiable {
        public var label: String
        public var value: String
        /// True only for the key's comment, which may be cut at its end. Every other value
        /// wraps and is shown whole.
        public var mayBeCut: Bool
        public var id: String { label }
    }

    /// Key, Server, User (only when named) and Fingerprint. A reason of another form is one
    /// Server row with the whole text.
    public static func sshRows(_ request: AccessRequest) -> [SSHRow] {
        var rows = [SSHRow(label: "Key", value: sshKey(request), mayBeCut: true)]
        let text = sshServer(request)
        guard let server = parseSSHServer(text) else {
            return rows + [SSHRow(label: "Server", value: text, mayBeCut: false)]
        }
        rows.append(SSHRow(label: "Server", value: server.host, mayBeCut: false))
        if let user = server.user {
            rows.append(SSHRow(label: "User", value: user, mayBeCut: false))
        }
        rows.append(SSHRow(label: "Fingerprint", value: server.fingerprint, mayBeCut: false))
        return rows
    }

    // MARK: Stored key

    public static let keyTitle = "The agent asks to use one of your keys"
    public static let keyHelp =
        "The key never enters the VM. Aviary puts it into the request on the way to this server. "
        + "With it the agent can do there what the key may do."

    /// Key, Server and Request. The request is cut by the gateway and has no query.
    public static func keyRows(_ request: AccessRequest) -> [SSHRow] {
        let parts = (request.reason ?? "").split(separator: " ", maxSplits: 1).map(String.init)
        var rows = [SSHRow(label: "Key", value: target(request), mayBeCut: true)]
        rows.append(
            SSHRow(label: "Server", value: visible(parts.first ?? unknown), mayBeCut: false))
        if parts.count == 2 {
            rows.append(SSHRow(label: "Request", value: visible(parts[1]), mayBeCut: false))
        }
        return rows
    }

    /// The rows of a request about a key, SSH or stored; nil for any other request.
    public static func keyFacts(_ request: AccessRequest) -> [SSHRow]? {
        switch request.kind {
        case .ssh: sshRows(request)
        case .key: keyRows(request)
        default: nil
        }
    }

    /// What an answer to a request about a key gives; nil when it needs no words.
    public static func answerHelp(_ answer: AccessAnswer, for request: AccessRequest) -> String? {
        if request.kind == .ssh { return sshAnswerHelp(answer) }
        guard request.kind == .key else { return nil }
        return switch answer {
        case .once: "Only the requests that wait now; the next one asks again"
        case .session: "Every request to this server with this key, until this run ends"
        case .project: "Every run of this project, until you replace or remove the key"
        case .deny: "This run does not ask again for this key and server"
        }
    }

    /// What an answer to an ssh request gives; nil for an answer it does not have.
    public static func sshAnswerHelp(_ answer: AccessAnswer) -> String? {
        switch answer {
        case .once: "Signs this one sign-in"
        case .session:
            "Also signs later sign-ins to the same server with this key, until this run ends"
        case .deny, .project: nil
        }
    }

    /// True for the Desktop run's request to change files in a folder:
    /// a `path` request whose target is an absolute folder. Other path requests name a relative
    /// protected path.
    public static func isDesktopFolder(_ request: AccessRequest) -> Bool {
        request.kind == .path && request.target.hasPrefix("/")
    }

    /// The sentence of a Desktop folder request.
    public static func desktopFolderLine(_ request: AccessRequest) -> String {
        "Claude Desktop wants to change files in \(visible(request.target))."
    }

    /// What stays true when the person allows it.
    public static let desktopFolderNote = "Other folders stay read-only."

    // MARK: The notification

    /// The longest target, and the longest name of a run, that a banner surely shows whole.
    static let bannerTarget = 40
    static let bannerName = 24

    /// The title line of the notification: what is asked for, and the run. Only the name of the run
    /// is cut, so macOS never cuts the title itself. The target stands in the body.
    public static func notificationTitle(_ request: AccessRequest, run: RunSummary?) -> String {
        if isDesktopFolder(request) { return "Claude Desktop wants to change files in" }
        let name = visible(runName(run, runId: request.runId))
        let short =
            name.count > bannerName ? name.prefix(bannerName - 1) + "\u{2026}" : name[...]
        return "\(kindWords(request.kind)) for \(short)"
    }

    /// The body: the target alone in the first line, then a note of Aviary's or the agent's reason
    /// with who says it before it. A root command and an SSH server are only in the panel.
    public static func notificationBody(_ request: AccessRequest) -> String {
        if request.kind == .root { return "Show it to read the command." }
        if request.kind == .ssh { return "Server: " + sshServer(request) }
        if request.kind == .key {
            return keyRows(request).prefix(2).map { "\($0.label): \($0.value)" }
                .joined(separator: "\n")
        }
        let second =
            isDesktopFolder(request)
            ? desktopFolderNote : reason(request).map { reasonLabel + " " + $0 }
        return ([target(request)] + [second].compactMap(\.self)).joined(separator: "\n")
    }

    /// Whether a banner surely shows the whole target. A character that is not ASCII
    /// may be wider than a letter, so it does not count as sure.
    public static func fitsBanner(_ request: AccessRequest) -> Bool {
        let shown = target(request)
        return shown.count <= bannerTarget && shown.allSatisfy(\.isASCII)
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

/// The notification categories: one per set of answers.
public enum AccessNotificationCategories {
    public static let prefix = "aviary.access."

    /// What a notification may offer. A root command and the use of an SSH key are never allowed
    /// from a banner, since the banner can cut the command or the server: it offers Deny only
    /// and the panel holds the rest. The same holds for a target that a banner may cut: nobody may allow a host whose end is not seen.
    public static func answers(for request: AccessRequest) -> [AccessAnswer] {
        AccessRequestPanelText.isClickOnly(request) || !AccessRequestPanelText.fitsBanner(request)
            ? [.deny] : request.answers
    }

    /// The action that opens the panel, beside Deny in a notification that offers no other answer.
    public static let showID = "show"
    public static let showTitle = "Show"

    /// Whether a notification with these answers also has "Show".
    public static func hasShow(_ answers: [AccessAnswer]) -> Bool { answers == [.deny] }

    /// The answer a notification's action gives to `request`, or nil when its banner did not offer
    /// it.
    public static func answer(_ action: String, to request: AccessRequest) -> AccessAnswer? {
        AccessAnswer(rawValue: action).flatMap { answers(for: request).contains($0) ? $0 : nil }
    }

    /// The category of a Desktop folder request: its third action is titled Always.
    public static let desktopFolderID = prefix + "desktop-folder"

    /// The category id for a set of answers, for example `aviary.access.deny-once-session`.
    public static func id(for answers: [AccessAnswer]) -> String {
        prefix + answers.map(\.rawValue).joined(separator: "-")
    }

    /// The category of `request`. A Desktop folder request keeps its own category only when
    /// the policy leaves all its answers on; a set that is not registered falls back to Deny
    /// only, so a banner always offers Deny.
    public static func id(for request: AccessRequest) -> String {
        let offered = answers(for: request)
        if AccessRequestPanelText.isDesktopFolder(request), offered == request.kind.answers {
            return desktopFolderID
        }
        return allAnswerSets.contains(offered) ? id(for: offered) : id(for: [.deny])
    }

    /// Every answer set a request can produce, in a stable order, for registering the
    /// categories: each kind's answers and every part of them that keeps Deny, since a policy's
    /// `access.answers` may leave any other answer out.
    public static var allAnswerSets: [[AccessAnswer]] {
        var sets: [[AccessAnswer]] = [[.deny]]
        for kind in AccessRequestKind.allCases where kind != .root {
            let others = kind.answers.filter { $0 != .deny }
            for mask in 0..<(1 << others.count) {
                let kept = others.enumerated().filter { mask & (1 << $0.offset) != 0 }
                let set = kind.answers.filter { $0 == .deny || kept.map(\.element).contains($0) }
                if !sets.contains(set) { sets.append(set) }
            }
        }
        return sets
    }
}
