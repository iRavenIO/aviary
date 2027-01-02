import AviaryKit
import Foundation

/// What the project folder's git says about where it stands.
public enum GitHead: Equatable, Sendable {
    case branch(String)
    /// No branch is checked out; the short form of the commit.
    case detached(String)
}

/// Reads the branch of a folder from its `.git/HEAD` as text. No `git` process runs and nothing is written.
public enum GitHeadReader {
    /// The largest `HEAD` or `.git` file read, in bytes; a larger one is not a git file.
    static let maxBytes = 4096

    /// The text of a `HEAD` file as a branch or a commit; nil when it is neither.
    public static func parse(_ text: String) -> GitHead? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let prefix = "ref: refs/heads/"
        if trimmed.hasPrefix(prefix) {
            let name = String(trimmed.dropFirst(prefix.count))
            return name.isEmpty ? nil : .branch(name)
        }
        let isCommit =
            trimmed.count >= 7 && trimmed.count <= 64 && trimmed.allSatisfy(\.isHexDigit)
        return isCommit ? .detached(String(trimmed.prefix(7))) : nil
    }

    /// The head of the git folder that holds `folder`: the folder itself or the nearest parent
    /// with a `.git`. A worktree's `.git` file is followed once. Nil when no git folder holds it.
    public static func head(of folder: String) -> GitHead? {
        guard folder.hasPrefix("/") else { return nil }
        var url = URL(fileURLWithPath: folder).standardizedFileURL
        while true {
            let git = url.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: git.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    return read(git.appendingPathComponent("HEAD")).flatMap(parse)
                }
                return worktreeHead(gitFile: git, base: url)
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return nil }
            url = parent
        }
    }

    private static func worktreeHead(gitFile: URL, base: URL) -> GitHead? {
        guard let text = read(gitFile) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let prefix = "gitdir:"
        guard line.hasPrefix(prefix) else { return nil }
        let path = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        let dir =
            path.hasPrefix("/")
            ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
        return read(dir.appendingPathComponent("HEAD")).flatMap(parse)
    }

    private static func read(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1), data.count <= maxBytes
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// One row of the session panel's Environment card: a key, its value and a smaller line under
/// the value.
public struct EnvironmentLine: Equatable, Sendable {
    public let key: String
    public let value: String
    public let detail: String?
    public let help: String?
    /// True until the value can be known; the panel draws a loading mark.
    public var isLoading = false
    /// False for "Not known", which the panel draws quietly.
    public var isKnown: Bool { value != RunEnvironmentText.notYetKnown }
}

/// The texts of the Environment card: where the run works.
public enum RunEnvironmentText {
    public static let title = "Environment"
    public static let noGit = "Not a git folder"
    public static let branchHelp =
        "The branch of the project folder on this Mac. An isolated run works on its own copy."

    public static let notYetKnown = "Not known"
    public static let copyWithReview = "A copy, with review"

    /// The rows of the card. `network`, `model` and `effort` come from what the app already
    /// has for the run (the policy, the newest turn's request). An unknown network says "Not
    /// known"; the model and the effort have no row before the first request names them.
    /// The Mac's own name is the help of its row: it is long, and it says less than "This Mac".
    /// The image name and the guest OS are not in the run's data, so the VM
    /// row shows the profile only.
    public static func lines(
        run: RunSummary, machine: String?, head: GitHead?, network: NetworkMode? = nil,
        networkLoading: Bool = false, model: String? = nil, effort: String? = nil
    ) -> [EnvironmentLine] {
        let mac = machine.flatMap { $0.isEmpty ? nil : EventRows.safe($0, limit: 64) }
        let folder = run.cwd
        let name = folder.split(separator: "/").last.map(String.init) ?? folder
        let machineLine =
            run.place.map {
                EnvironmentLine(
                    key: "Machine", value: RunPlaceText.name($0), detail: RunPlaceText.level($0),
                    help: nil)
            }
            ?? EnvironmentLine(
                key: "Machine", value: "This Mac",
                detail: run.profile.isEmpty ? "VM" : "VM, \(run.profile)", help: mac)
        let live = run.place?.folder
        var lines = [
            machineLine,
            EnvironmentLine(key: "Folder", value: name, detail: folder, help: folder),
            EnvironmentLine(
                key: "Files", value: live == nil ? copyWithReview : RunPlaceText.liveTitle,
                detail: live.map(RunPlaceText.folderState), help: nil),
            EnvironmentLine(
                key: "Branch", value: branchWord(head), detail: detachedNote(head),
                help: branchHelp),
            EnvironmentLine(
                key: "Network", value: network.map(SessionSettingsText.networkMode) ?? notYetKnown,
                detail: nil, help: nil, isLoading: network == nil && networkLoading),
        ]
        if let signIn = run.place?.signIn {
            lines.append(
                EnvironmentLine(
                    key: "Sign-in", value: EventRows.safe(signIn, limit: 64), detail: nil, help: nil
                ))
        }
        if let model {
            lines.append(
                EnvironmentLine(
                    key: "Model", value: ModelName.short(model), detail: "last used",
                    help: EventRows.safe(model, limit: 64)))
        }
        if let effort {
            lines.append(
                EnvironmentLine(
                    key: "Effort", value: EventRows.safe(effort, limit: 32), detail: "last used",
                    help: nil))
        }
        return lines
    }

    static func branchWord(_ head: GitHead?) -> String {
        switch head {
        case .branch(let name): EventRows.safe(name, limit: 120)
        case .detached(let commit): commit
        case nil: noGit
        }
    }

    static func detachedNote(_ head: GitHead?) -> String? {
        if case .detached = head { return "No branch, a commit is checked out" }
        return nil
    }
}
