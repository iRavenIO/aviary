import AviaryKit
import Foundation

// The guide Aviary gives an agent at start (amendments C74 and C83; next version plan, stage B).
//
// Every run gets a short note on where it lives, filled in per run. Aviary gives no advice on
// models, subagents or tokens. The agent definition's `guidePath` says where the text goes, so
// it is read once at start and then cached; no hook prints anything, so no hook costs tokens.

/// The guide's text of a run, and the switches of Claude Code's quiet environment.
public enum AgentGuide {
    /// The agent whose side requests the quiet environment stops.
    public static let agentId = "claude-code"

    /// The switches that stop Claude Code's side requests in the VM (owner's request,
    /// 7 December 2026): the updater, telemetry, error reports and the install of the official
    /// plugin list. The allow list refuses them anyway; without the switches each start shows
    /// refused rows on the Network page. The person's own configuration can set another value.
    public static let quietEnvironment: [String: String] = [
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
    ]

    /// How the run's network answers.
    public enum Network: Sendable, Equatable {
        case allowList, openWithBlockList, blocked

        public init(_ mode: NetworkMode) {
            switch mode {
            case .allowlist, .agentMcp: self = .allowList
            case .open: self = .openWithBlockList
            case .blocked: self = .blocked
            }
        }
    }

    /// What the guide says about this run.
    public struct Facts: Sendable, Equatable {
        public var network: Network
        /// True when the project folder is a copy that the person reviews; false when it is
        /// the person's own folder, shared with the VM.
        public var workspaceIsCopy: Bool
        /// The project folder's path in the VM.
        public var projectPath: String
        public var forwardedPorts: [Int]
        /// The paths in the VM of the further folders, read-only.
        public var furtherFolders: [String]
        /// True when `aviary-request` is in the VM (guest protocol 9 or more; stage C).
        public var hasRequestCommand: Bool
        /// True when files the person changes on the Mac appear in the copy (stage E).
        public var filesSyncFromMac: Bool
        /// True when `docker` and `docker compose` work in the VM (guest protocol 10 or more;
        /// stage K).
        public var hasContainers: Bool
        /// True for a run whose filesystem mode is `direct` (shared-folder plan, W8).
        public var isDirect: Bool

        public init(
            network: Network, workspaceIsCopy: Bool, projectPath: String,
            forwardedPorts: [Int] = [], furtherFolders: [String] = [],
            hasRequestCommand: Bool = false, filesSyncFromMac: Bool = false,
            hasContainers: Bool = false, isDirect: Bool = false
        ) {
            self.network = network
            self.workspaceIsCopy = workspaceIsCopy
            self.projectPath = projectPath
            self.forwardedPorts = forwardedPorts
            self.furtherFolders = furtherFolders
            self.hasRequestCommand = hasRequestCommand
            self.filesSyncFromMac = filesSyncFromMac
            self.hasContainers = hasContainers
            self.isDirect = isDirect
        }
    }

    /// The guide for a run with `facts`: at most 60 lines of at most 120 characters.
    public static func text(_ facts: Facts) -> String {
        var lines = [
            "# Where you run (Aviary)",
            "",
        ]
        if facts.hasRequestCommand {
            // Stage R: the guest of protocol 9 asks the person for root through `sudo`.
            lines += [
                "You run inside a Linux virtual machine that Aviary made for this run. It is yours to",
                "change. You have no root by default. `sudo <command>` asks the person; when allowed,",
                "the command runs as root. Nothing you install reaches the Mac.",
            ]
        } else {
            lines += [
                "You run inside a Linux virtual machine that Aviary made for this run. It is yours to",
                "change, but you have no sudo and no root password: install tools in your home folder",
                "(for example with pip --user or npm --prefix). When you need a system package, say",
                "which one; the person adds it to the run's image. Nothing you install reaches the Mac.",
            ]
        }
        lines.append("")
        if facts.workspaceIsCopy {
            lines.append(
                "The project is at \(facts.projectPath). It is a copy of the person's project.")
            lines.append("The person reviews your changes before they reach the Mac.")
            if facts.filesSyncFromMac {
                lines.append("Files the person changes on the Mac appear here by themselves.")
            }
        } else {
            lines.append(
                "The project is at \(facts.projectPath). It is the person's own folder on the Mac:")
            lines.append("your changes land there directly.")
        }
        if facts.isDirect {
            lines += directLines(hasRequestCommand: facts.hasRequestCommand)
        }
        for folder in facts.furtherFolders {
            lines.append("\(folder) is a further folder of the person, read-only.")
        }
        if !facts.forwardedPorts.isEmpty {
            let ports = facts.forwardedPorts.map(String.init).joined(separator: ", ")
            lines.append("Ports \(ports) of this VM are forwarded to the Mac.")
        }
        if facts.hasContainers {
            // Stage K: the guest of protocol 10 runs rootless Podman with `docker` and Compose.
            lines.append("`docker` and `docker compose` work here (Podman, no root needed).")
            lines.append(
                "Published ports are reached from the Mac through the run's port forwarding.")
        }
        lines.append("")
        switch facts.network {
        case .allowList:
            lines.append(
                "Only allowed hosts answer. A name that does not resolve or a 403 from the proxy")
            lines.append("means the host is not allowed. It is a rule, not a fault.")
        case .openWithBlockList:
            lines.append("Most hosts answer; some are blocked.")
        case .blocked:
            lines.append("There is no network.")
        }
        lines.append(
            "Do not try to get around a block: no other DNS server, no tunnel, no proxy, no change")
        lines.append("to the network setup. Ask instead.")
        if facts.hasRequestCommand {
            lines.append(
                "`aviary-request host <name> --reason \"<why>\"` asks the person. It prints")
            lines.append(
                "`allowed` or `denied`. After `allowed`, try again. After `denied`, go on without it"
            )
            lines.append("and say so.")
        } else {
            lines.append(
                "When you need a blocked host, say which host and why; the person can allow it.")
        }
        lines.append("Git over SSH has no key here. Use HTTPS remotes.")
        lines.append("")
        lines.append(
            "Secrets are held outside the VM. An API key you see here is a placeholder; that is")
        lines.append("expected.")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The paragraph of a Direct run: the shared folder, the read-only paths, shared history.
    static func directLines(hasRequestCommand: Bool) -> [String] {
        var lines = [
            "You work in the person's own project folder, shared with the Mac. Every change is in",
            "their folder at once, and they may edit the same files while you work. There is no",
            "review step and no undo; commits you make are in their repository.",
            "These paths are read-only for you: .git/hooks, .git/config, .gitmodules,",
            ".gitattributes, .claude, .codex, .cursor, .factory, .mcp.json, .vscode, .idea, .zed,",
            ".husky, .pre-commit-config.yaml, lefthook.yml, .lefthook.yml, .envrc.",
        ]
        if hasRequestCommand {
            lines += [
                "To change one, ask the person: `aviary-request path <path in the project>",
                "--reason \"<why>\"`. The path is relative to the project root.",
            ]
        } else {
            lines.append("To change one, say which path and why; the person can allow it.")
        }
        lines.append(
            "Do not rewrite git history the person already has (no force push, no rebase of shared")
        lines.append("commits) unless they ask.")
        return lines
    }
}
