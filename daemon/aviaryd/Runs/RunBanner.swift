import AviaryKit
import AviaryWorkspace
import Foundation

/// The banner and the result line of a run (spec 3.3 steps 7 and 9, amendment B13, ruling R11).
public enum RunBanner {
    /// The prefix of every line the shim prints.
    public static let prefix = "Aviary \u{25B8} "

    /// The line B13 asks for.
    public static let dependencyLine = "dependency folders start empty each run"

    /// The network a run VM really has. The banner says this and nothing more.
    public enum Network: Sendable, Equatable {
        /// M2a, Release build: the VM has no network device.
        case none
        /// M2a, Debug build: av-netstack with the development relay (DNS and TCP 80 and 443 to
        /// public addresses). No policy and no record exist until M3.
        case developmentRelay
        /// M3: the policy is enforced, so the configured mode and rules are what the VM gets.
        case policy

        /// What every build gives a run VM from M3 on: its own gateway with the run's policy
        /// (M3 plan task 15).
        public static var thisBuild: Network { .policy }
    }

    /// The lines of the banner. The first names every dimension (spec 3.3 step 7): agent,
    /// project and image, guest, filesystem, user, network, and what happens to the changes.
    /// The lines after it are the notes about the workspace and, when a saved agent state was
    /// restored, the line of plan ruling T15.
    public static func lines(
        agent: String, project: String, imageVersion: Int?, config: FrozenRunConfig,
        workspace: RunWorkspaceOutcome, network: Network,
        restoredState: AgentStateSummary? = nil, timeZone: TimeZone = .current,
        imageLabel: String? = nil
    ) -> [String] {
        var parts = [agent]
        // A golden image has no whole-number version; its label names its version and tag.
        let image = imageLabel ?? imageVersion.map { "image v\($0)" } ?? "base image"
        parts.append("\(project) \(image)")
        parts.append("Linux")
        parts.append(
            config.filesystemMode == .isolated ? "copy of project" : "DIRECT: writes this folder")
        parts.append("user \(config.guestUser.name)")
        switch network {
        case .none:
            parts.append("no network")
        case .developmentRelay:
            parts.append("network: development relay, no policy")
        case .policy:
            switch config.networkMode {
            case .allowlist:
                let count = config.allowRuleCount
                parts.append("allowlist (\(count) \(count == 1 ? "rule" : "rules"))")
            case .open:
                parts.append("open network, monitored")
            case .blocked:
                parts.append("blocked: only the agent's own service")
            case .agentMcp:
                parts.append("agent and its MCP servers only")
            }
        }
        switch config.changeApply {
        case .manual: parts.append("changes held for review")
        case .automatic: parts.append("changes applied automatically")
        }
        var out = [prefix + parts.joined(separator: " \u{00B7} ")]
        out.append(prefix + dependencyLine)
        if workspace.excludedCount > 0 {
            out.append(
                prefix + "\(workspace.excludedCount) secret file(s) are not in the workspace")
        }
        if workspace.gitDataRemoved {
            out.append(prefix + "no git data in the workspace (.git is a file)")
        }
        // Amendment A5, plan ruling T7: shown before the run starts. The text names paths in
        // their printable form only (ruling T10), so it holds no terminal control.
        if let warning = workspace.trackedExcludedWarning {
            out.append(prefix + warning)
        }
        if let restoredState {
            out.append(prefix + restoredState.bannerLine(timeZone: timeZone))
        }
        return out
    }

    /// "12m 34s", "45s" or "1h 02m".
    public static func duration(seconds: Int) -> String {
        let total = max(seconds, 0)
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(String(format: "%02d", total % 60))s" }
        return "\(total / 3600)h \(String(format: "%02d", (total % 3600) / 60))m"
    }

    /// The result line of the preview (the review wording is M4):
    /// `finished in <time> · changes kept in <folder>`.
    public static func resultLine(seconds: Int, folder: String?) -> String {
        var text = prefix + "finished in \(duration(seconds: seconds))"
        if let folder { text += " \u{00B7} changes kept in \(folder)" }
        return text
    }
}
