import AviaryKit
import Foundation

/// What the New Run sheet sends (remaining tasks, group N): the folder, the agent, and the
/// run-level overrides of `aviary run`. Every override is nil ("Default") until the person picks
/// a value, so the sheet sends only what the person chose and the daemon stays the judge.
public struct NewRunChoice: Equatable, Sendable, Codable {
    /// The project folder, an absolute path. Nil until picked.
    public var folder: String?
    public var agentId: String?
    /// `--model`. Nil leaves the files'.
    public var model: String?
    /// `--effort`. Nil leaves the files'.
    public var effort: String?
    /// `--net`.
    public var networkMode: NetworkMode?
    /// `--allow`, one host per line as typed. Empty lines are dropped when sent.
    public var allowText: String = ""
    /// `--fs`.
    public var filesystemMode: FilesystemMode?
    /// `--user`: `agent` or `root`.
    public var guestUser: String?
    /// `--apply`.
    public var changeApply: ChangeApplyMode?
    /// `--cpus`.
    public var cpus: Int?
    /// `--memory`, such as `8GB` or `512 MB`.
    public var memory: String?
    /// `--profile`, the security profile.
    public var profile: String?

    public init(folder: String? = nil, agentId: String? = nil) {
        self.folder = folder
        self.agentId = agentId
    }

    /// The security profiles `aviary run --profile` names.
    public static let profiles = ["strict", "open-network", "direct", "full-access"]
    /// The guest users of `--user`.
    public static let guestUsers = ["agent", "root"]
    /// The highest `--cpus` (the CLI's `maxCpus`).
    public static let maxCpus = 256

    /// The hosts of the allow list: one per line, trimmed, empty lines dropped. Nil when none.
    public var allowHosts: [String]? {
        let hosts = allowText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return hosts.isEmpty ? nil : hosts
    }

    /// Whether a memory text has the schema's form (`^[1-9][0-9]* ?(MB|GB)$`, at most 32 bytes),
    /// as the CLI checks it.
    public static func isMemoryForm(_ text: String) -> Bool {
        text.utf8.count <= 32 && text.wholeMatch(of: #/[1-9][0-9]* ?(MB|GB)/#) != nil
    }

    /// Why Start is off, or nil when it is on: a folder and an agent are set, and a typed model,
    /// CPU count or memory has the form the CLI accepts.
    public var startBlocker: String? {
        guard let folder, !folder.isEmpty else { return "Choose a project folder." }
        guard let agentId, !agentId.isEmpty else { return "Choose an agent." }
        if let model, !SessionSettingsText.isModelName(model) {
            return "The model name is not valid."
        }
        if let cpus, !(1...Self.maxCpus).contains(cpus) {
            return "CPUs must be a whole number from 1 to \(Self.maxCpus)."
        }
        if let memory, !Self.isMemoryForm(memory) {
            return "Memory must be a whole number and MB or GB, such as 8GB or 512 MB."
        }
        return nil
    }

    public var canStart: Bool { startBlocker == nil }

    /// Whether a choice of the folded "More" part is set, so the sheet opens it.
    public var hasMoreChoices: Bool {
        networkMode != nil || allowHosts != nil || filesystemMode != nil || guestUser != nil
            || changeApply != nil || cpus != nil || memory != nil || profile != nil
    }

    /// The request of `startRun`, or nil while Start is off. The folder is the project root and
    /// the working folder, as for `resumeRun`: the daemon finds the project's root from it.
    /// The run starts detached (ruling E77); the Terminal tab attaches to it.
    public func request() -> StartRunRequest? {
        guard canStart, let folder, let agentId else { return nil }
        var request = StartRunRequest(
            agentId: agentId, projectRoot: folder, workingFolder: folder, detached: true)
        request.profile = profile
        request.filesystemMode = filesystemMode
        request.guestUser = guestUser.map { GuestUser($0) }
        request.networkMode = networkMode
        request.allow = allowHosts
        request.changeApply = changeApply
        request.cpus = cpus
        request.memory = memory
        request.model = model
        request.effort = effort
        return request
    }

    // MARK: Posture warnings

    /// Spec is silent: `aviary run` prints no warning of its own for these flags. The app's
    /// lines say what the session panel and the access sheet say for the same widening.
    public static let openNetworkWarning =
        "Open network: every host becomes reachable for this run."
    public static let rootWarning =
        "Root: the agent runs as root and can change anything in the VM. The network stays "
        + "controlled on the Mac."

    /// One line for each choice that widens the posture: open network (by mode or by the
    /// `open-network` profile) and the root user.
    public var warnings: [String] {
        var out: [String] = []
        if networkMode == .open || profile == "open-network" { out.append(Self.openNetworkWarning) }
        if guestUser == "root" { out.append(Self.rootWarning) }
        return out
    }

    // MARK: Memory per folder

    /// The choice kept for a folder, with the folder set; nil when none is kept. Only the
    /// options are kept, never a secret.
    public static func remembered(folder: String, in defaults: UserDefaults) -> NewRunChoice? {
        guard let data = defaults.data(forKey: memoryKey(folder)),
            var choice = try? JSONDecoder().decode(NewRunChoice.self, from: data)
        else { return nil }
        choice.folder = folder
        return choice
    }

    /// Keeps this choice for its folder. Nothing is kept without a folder.
    public func remember(in defaults: UserDefaults) {
        guard let folder, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.memoryKey(folder))
    }

    static let memoryPrefix = "newRun.lastChoice."

    static func memoryKey(_ folder: String) -> String { memoryPrefix + folder }
}

/// An agent the sheet offers: the definition's id, name, suggested models and effort levels.
public struct NewRunAgent: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// `launch.models`; empty when the definition suggests none.
    public var models: [String]
    /// `launch.effortLevels`; empty when the agent takes no effort level.
    public var effortLevels: [String]

    public init(id: String, title: String, models: [String] = [], effortLevels: [String] = []) {
        self.id = id
        self.title = title
        self.models = models
        self.effortLevels = effortLevels
    }

    /// The agents of the definitions in the app's bundle, as Setup reads them (by file name);
    /// Claude Code alone when the folder cannot be read.
    public static func builtIn(
        folder: URL? = Bundle.main.resourceURL?.appendingPathComponent("agents")
    ) -> [NewRunAgent] {
        let fallback = [NewRunAgent(id: "claude-code", title: "Claude Code")]
        guard let folder,
            let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)
        else { return fallback }
        let found: [NewRunAgent] =
            files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file),
                    let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                    let id = top["id"] as? String, let name = top["name"] as? String
                else { return nil }
                let launch = top["launch"] as? [String: Any] ?? [:]
                return NewRunAgent(
                    id: id, title: name, models: launch["models"] as? [String] ?? [],
                    effortLevels: launch["effortLevels"] as? [String] ?? [])
            }
        return found.isEmpty ? fallback : found
    }
}
