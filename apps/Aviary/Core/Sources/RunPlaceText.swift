import AviaryKit
import Foundation

/// Something the page of a cluster run says above its tabs.
public struct RunPlaceNotice: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case standby, away, line, terminal, log, folder, undo, changes
    }
    public var kind: Kind
    public var title: String
    public var message: String
    public var id: String { kind.rawValue }
}

/// The words for a run on a cluster. What a cluster said is cut and made printable here once more,
/// and stands only inside a sentence of the app.
public enum RunPlaceText {
    public static let thisMac = "This Mac"
    public static let preview = "Runs on a cluster are a preview."
    public static let add = "Add a cluster\u{2026}"

    public static func levelTitle(_ level: RunLevel) -> String {
        switch level {
        case .vm: "Virtual machine"
        case .sandbox: "Sandbox"
        case .container: "Container"
        }
    }

    public static func levelNote(_ level: RunLevel) -> String {
        switch level {
        case .vm: "The run has a machine of its own, as on this Mac."
        case .sandbox:
            "The run has a kernel of its own, in software. It is less apart than a virtual machine."
        case .container:
            "The run shares the kernel of a server with others. It is the least apart of the three."
        }
    }

    public static let copyTitle = "A copy, with review"
    public static let liveTitle = "The folder itself, live"
    public static let liveWarning =
        "Live folder: what the agent changes on the cluster changes in your folder at once, without "
        + "review. You can undo it when the run has ended."
    public static let sshNote =
        "The key stays on this Mac. Each use is asked here, and needs the connection to this Mac."

    public static func name(_ place: RunPlaceState) -> String {
        EventRows.safe(place.name, limit: 64)
    }

    /// The place and the level in one line. Where the level is not the one that was asked, both stand.
    public static func caption(_ place: RunPlaceState) -> String {
        "\(name(place)), \(level(place))"
    }

    public static func level(_ place: RunPlaceState) -> String {
        let asked = levelTitle(place.askedLevel).lowercased()
        guard let level = place.level, level != place.askedLevel else { return asked }
        return "\(levelTitle(level).lowercased()), asked: \(asked)"
    }

    /// What the page says above its tabs, the most important first.
    public static func notices(_ run: RunSummary, timeZone: TimeZone = .current) -> [RunPlaceNotice]
    {
        guard let place = run.place else { return [] }
        var out: [RunPlaceNotice] = []
        func say(_ kind: RunPlaceNotice.Kind, _ title: String, _ message: String) {
            out.append(RunPlaceNotice(kind: kind, title: title, message: message))
        }
        if let fault = place.logFault {
            say(.log, "The log of this run is not proven", EventRows.safe(fault, limit: 300))
        }
        if let folder = place.folder, folder.waits, !run.state.isEnded {
            say(.folder, "Files wait for your choice", folderText(folder))
        }
        if let since = place.standbySince {
            say(
                .standby, "Waiting for your Mac",
                "Since \(Formatting.timestamp(since, timeZone: timeZone)) the run stands still: it "
                    + "needs this Mac, and the connection to it is broken. It goes on by itself when "
                    + "the connection is back.")
        } else if place.line == false {
            say(
                .line, "The connection to this Mac is broken",
                "What the run asks this Mac waits. Aviary connects again by itself.")
        }
        if let away = place.away {
            say(
                .away, "The cluster does not answer",
                "The run may go on there. What you see is the last known state. "
                    + EventRows.safe(away, limit: 300))
        } else if let terminal = place.terminal {
            say(.terminal, "The terminal is not connected", EventRows.safe(terminal, limit: 300))
        }
        if let folder = place.folder, run.state.isEnded, folder.fromRun > 0 || folder.waits {
            let kept = folder.waits ? "\(folderText(folder)) Your version of them stayed. " : ""
            say(
                .undo, "This run worked in your folder",
                "\(files(folder.fromRun)) came from it. " + kept
                    + "You can put your folder back as it was before.")
        }
        if place.changesPending {
            say(
                .changes, "The changes are on their way",
                "The run has ended. Its changed files are still being copied to this Mac.")
        }
        return out
    }

    private static func files(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }

    static func folderText(_ folder: RunFolderState) -> String {
        var parts: [String] = []
        let conflicts = folder.conflicts.count
        if conflicts > 0 {
            parts.append(
                conflicts == 1
                    ? "1 file was changed on both sides, or can start a program on this Mac."
                    : "\(conflicts) files were changed on both sides, or can start a program on this Mac."
            )
        }
        let deletes = folder.runDeletes.count + folder.macDeletes.count
        if deletes > 0 {
            parts.append(
                deletes == 1 ? "1 deletion waits." : "\(deletes) deletions at once wait.")
        }
        return parts.joined(separator: " ")
    }

    /// How the live folder stands, for the Environment card.
    public static func folderState(_ folder: RunFolderState) -> String {
        "\(files(folder.files)), \(folder.toRun) sent, \(folder.fromRun) came back"
    }

    // MARK: The sign-in, before the start

    /// Which sign-in pays, and whether the run needs this Mac for it. Nil without one.
    public static func signIn(_ reply: SignInWaysReply) -> String? {
        guard let way = reply.ways.first(where: { $0.id == reply.current && $0.state != .empty })
        else { return nil }
        let title = EventRows.safe(way.title, limit: 64)
        return way.setup.isLink
            ? "\(title) pays. It stays on this Mac, so the run waits while this Mac sleeps or is away."
            : "\(title) pays. It is sealed for this run, which goes on without this Mac."
    }
}
