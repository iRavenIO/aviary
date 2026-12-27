import AviaryKit
import Foundation

// The guide Aviary gives an agent at start.
//
// Every run gets a short note on where it lives, filled in per run. Aviary gives no advice on
// models, subagents or tokens. The agent definition's `guidePath` says where the text goes, so
// it is read once at start and then cached; no hook prints anything, so no hook costs tokens.

/// The guide's text of a run.
public enum AgentGuide {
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
        /// True when `aviary-request` is in the VM (guest protocol 9 or more).
        public var hasRequestCommand: Bool
        /// True when files the person changes on the Mac appear in the copy.
        public var filesSyncFromMac: Bool
        /// True when `docker` and `docker compose` work in the VM (guest protocol 10 or more).
        public var hasContainers: Bool
        /// True for a run whose filesystem mode is `direct`.
        public var isDirect: Bool
        /// True when the run has the `aviary-browser` MCP server (guest protocol 13 or more).
        public var hasBrowser: Bool
        /// `run.agent.skipPermissions`: tool calls run without asking the person.
        public var skipPermissions: Bool
        /// The VM's CPU count and memory; a count of 0 leaves the line out.
        public var cpus: Int
        public var memoryBytes: UInt64
        /// True when the run holds the subagent definitions (guest protocol 16 or more).
        public var hasSubagents: Bool
        /// True when a long Bash output is saved to a file: the hook set `aviary-context` on a
        /// guest of protocol 16 or more, with Sift not in the run.
        public var savesOutput: Bool
        /// True when a whole-file read of a long file is refused: the hook set `aviary-context`
        /// on a guest of protocol 16 or more.
        public var hasReadGate: Bool
        /// `run.agent.fold`: `off`, `rules` or `model`.
        public var foldMode: String
        /// The conversation's task folder, as the agent names it.
        public var taskFolder: String
        /// True when the run gets the SSH agent socket: the same fact as
        /// `configureRun.sshAgent`.
        public var hasSSHKey: Bool

        public init(
            network: Network, workspaceIsCopy: Bool, projectPath: String,
            forwardedPorts: [Int] = [], furtherFolders: [String] = [],
            hasRequestCommand: Bool = false, filesSyncFromMac: Bool = false,
            hasContainers: Bool = false, isDirect: Bool = false, hasBrowser: Bool = false,
            skipPermissions: Bool = false, cpus: Int = 0, memoryBytes: UInt64 = 0,
            hasSubagents: Bool = false, savesOutput: Bool = false, hasReadGate: Bool = false,
            foldMode: String = "off", taskFolder: String = "~/.aviary/task",
            hasSSHKey: Bool = false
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
            self.hasBrowser = hasBrowser
            self.skipPermissions = skipPermissions
            self.cpus = cpus
            self.memoryBytes = memoryBytes
            self.hasSubagents = hasSubagents
            self.savesOutput = savesOutput
            self.hasReadGate = hasReadGate
            self.foldMode = foldMode
            self.taskFolder = taskFolder
            self.hasSSHKey = hasSSHKey
        }
    }

    /// The guide for a run with `facts`: at most 90 lines of at most 120 characters, under 6 KiB.
    public static func text(_ facts: Facts) -> String {
        var lines = [
            "# Where you run (Aviary)",
            "",
            "You run inside a Linux virtual machine that Aviary made for this run. It is yours to",
            "change. Nothing you install reaches the Mac.",
        ]
        if let size = sizeLine(cpus: facts.cpus, memoryBytes: facts.memoryBytes) {
            lines.append(size)
        }
        lines.append(
            facts.skipPermissions
                ? "Tool calls run without asking the person."
                : "Tool calls ask the person first, unless a rule allows them.")

        lines += ["", "## What you may do", ""]
        lines += whatYouMayDo(facts)
        if facts.hasBrowser { lines += browserLines() }

        lines += ["", "## Where the files are", ""]
        lines += projectLines(facts)
        if facts.workspaceIsCopy && facts.filesSyncFromMac {
            lines.append("Files the person changes on the Mac appear here by themselves.")
        }
        if facts.isDirect {
            lines += directLines(hasRequestCommand: facts.hasRequestCommand)
        }
        for folder in facts.furtherFolders {
            lines.append("\(folder) is a further folder of the person, read-only.")
        }
        if facts.foldMode == "rules" || facts.foldMode == "model" {
            lines += [
                "Aviary may replace finished turns of this conversation with a summary. Keep the",
                "task's state (goal, decisions, open steps, files) in the notes file",
                "`\(facts.taskFolder)/state.md`",
                "and read it when a summary appears.",
            ]
        }
        if facts.savesOutput {
            // The output cap belongs to the hook set.
            lines += [
                "A long output of a command that succeeds is saved to a file; the result gives its"
                    + " path, start and end.",
                "A command that may fail with a long output you send to a file yourself"
                    + " (`cmd > file 2>&1`), then grep it.",
            ]
        }

        lines += ["", "## How to ask", ""]
        lines += howToAsk(facts)

        lines += ["", "## Secrets", ""]
        lines += secretsLines

        if facts.hasSubagents {
            lines += [
                "", "## How to work", "",
                "Understand the task and split it into small tasks.",
                "Give reading of files and logs to `reader`, and running of tests and long commands to",
                "`runner`. Give each small task to `builder` with a brief that names the goal, the files",
                "and lines, the output and the limits. Keep one writer at a time.",
                "Send consecutive tasks to the same subagent with `SendMessage`. Use `builder-long` or",
                "`reviewer-long` only when you need the same subagent again after a gap of 5 to 60 minutes.",
                "After the last task of a feature, ask `reviewer` once. Send its faults to the same builder,",
                "then send the same reviewer the list and ask it to check only the fixes.",
                "Run only the tests of what changed. Rerun a failed test alone; fix a flaky test yourself.",
                "Start commands that take minutes in the background, and run the long checks together at",
                "the end.",
            ]
            if facts.hasReadGate {
                lines.append(
                    "A whole-file read of a long file is refused: read a range, or ask `reader`.")
            }
            lines.append("The skill `aviary-work` has the details.")
        }
        if facts.foldMode == "model" {
            lines += [
                "", "## Turn summary", "",
                "End every answer with a section that starts with the line `Turn summary:` and has",
                "at most 8 lines: what was asked, what you did, files changed, decisions, what is",
                "open. Aviary uses it as the summary of the turn.",
            ]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The lines of the guide's "What you may do" section, without its heading.
    static func whatYouMayDo(_ facts: Facts) -> [String] {
        var lines: [String] = []
        if facts.hasRequestCommand {
            // The guest of protocol 9 asks the person for root through `sudo`.
            lines += [
                "Root: you have no root by default. `sudo <command>` asks the person; when allowed,",
                "the command runs as root.",
            ]
        } else {
            lines += [
                "Root: you have no sudo and no root password. Install tools in your home folder",
                "(for example with pip --user or npm --prefix). When you need a system package, say",
                "which one; the person adds it to the run's image.",
            ]
        }
        switch facts.network {
        case .allowList:
            lines += [
                "Network: only allowed hosts answer. A name that does not resolve or a 403 from the",
                "proxy means the host is not allowed. It is a rule, not a fault.",
            ]
        case .openWithBlockList:
            lines.append("Network: most hosts answer; some are blocked.")
        case .blocked:
            lines.append("Network: there is no network.")
        }
        lines += [
            "Do not try to get around a block: no other DNS server, no tunnel, no proxy, no change",
            "to the network setup. Ask instead.",
        ]
        if facts.hasContainers {
            // The guest of protocol 10 runs rootless Podman with `docker` and Compose.
            lines += [
                "Containers: `docker` and `docker compose` work here (Podman, no root needed).",
                "Published ports are reached from the Mac through the run's port forwarding.",
            ]
        }
        if !facts.forwardedPorts.isEmpty {
            let ports = facts.forwardedPorts.map(String.init).joined(separator: ", ")
            lines.append("Ports \(ports) of this VM are forwarded to the Mac.")
        }
        return lines
    }

    /// The lines of the guide's "How to ask" section, without its heading.
    static func howToAsk(_ facts: Facts) -> [String] {
        var lines: [String] = []
        if facts.hasRequestCommand {
            lines += [
                "`aviary-request host <name> --reason \"<why>\"` asks the person. It prints",
                "`allowed` or `denied`. After `allowed`, try again. After `denied`, go on without it",
                "and say so.",
            ]
        } else {
            lines.append(
                "When you need a blocked host, say which host and why; the person can allow it.")
        }
        lines += sshLines(facts)
        return lines
    }

    /// What the guide says about Git over SSH.
    static func sshLines(_ facts: Facts) -> [String] {
        if facts.hasSSHKey {
            return [
                "Git over SSH works; the host must be allowed for port 22, which is asked for by itself.",
                "A use of the SSH key can ask the person: do it once, and do not repeat it after a refusal.",
                "After a refusal you can use the HTTPS address of the repository instead.",
                "The key is not in the VM, and signing commits with it does not work.",
            ]
        }
        if facts.network == .blocked { return ["No SSH key is available in this run."] }
        return ["No SSH key is available in this run; use HTTPS for Git."]
    }

    /// The line or lines that say where the project is and who reviews the changes.
    static func projectLines(_ facts: Facts) -> [String] {
        if facts.workspaceIsCopy {
            return [
                "The project is at \(facts.projectPath). It is a copy of the person's project.",
                "The person reviews your changes before they reach the Mac.",
            ]
        }
        return [
            "The project is at \(facts.projectPath). It is the person's own folder on the Mac:",
            "your changes land there directly.",
        ]
    }

    /// The lines of the guide's "Secrets" section, without its heading.
    static let secretsLines = [
        "Secrets are held outside the VM. An API key you see here is a placeholder; that is",
        "expected.",
    ]

    /// What a `builder` or `reviewer` subagent needs from the guide, made by the guide's own
    /// code so the two cannot drift: what you may do, where
    /// the project is (and the Direct rules of a Direct run), how to ask, and the secrets line.
    static func subagentSections(_ facts: Facts) -> String {
        var files = projectLines(facts)
        if facts.isDirect {
            files += directLines(hasRequestCommand: facts.hasRequestCommand)
        }
        let lines =
            ["## What you may do", ""] + whatYouMayDo(facts)
            + ["", "## Where the files are", ""] + files
            + ["", "## How to ask", ""] + howToAsk(facts)
            + ["", "## Secrets", ""] + secretsLines
        return lines.joined(separator: "\n")
    }

    /// "This VM has 4 CPUs and 8 GiB of memory."; nil when the CPU count is unknown.
    static func sizeLine(cpus: Int, memoryBytes: UInt64) -> String? {
        guard cpus > 0 else { return nil }
        let cpuText = "\(cpus) CPU\(cpus == 1 ? "" : "s")"
        guard memoryBytes > 0 else { return "This VM has \(cpuText)." }
        let gib = Double(memoryBytes) / 1_073_741_824
        let mem = gib == gib.rounded() ? "\(Int(gib)) GiB" : String(format: "%.1f GiB", gib)
        return "This VM has \(cpuText) and \(mem) of memory."
    }

    /// The browser paragraph: eight lines at most.
    static func browserLines() -> [String] {
        [
            "A browser runs in this VM. Use the `aviary-browser` tools. The person sees every tab",
            "and can take control. Every page tool needs a `pageId` from `list_pages`.",
            "When a site needs a sign-in, ask the person to sign in in the Browser tab, and wait.",
            "Never ask for a password in chat. Pages served from this VM are marked to the person.",
            // The browser draws at scale 2, so a screenshot has four times the
            // pixels of its page size.
            "Pages draw at scale 2: take viewport screenshots in JPEG, not full-page ones.",
            // The agent once used curl to "check a website" and did
            // not find the tools, which an agent may load only on demand.
            "To look at a web page, use the browser, not curl. If the `aviary-browser` tools are",
            "not listed, search for them by that name with your tool search.",
        ]
    }

    /// The paragraph of a Direct run: the shared folder, the read-only paths, shared history.
    static func directLines(hasRequestCommand: Bool) -> [String] {
        let paths = RunCoordinator.directProtectedPaths
        var lines = [
            "You work in the person's own project folder, shared with the Mac. Every change is in",
            "their folder at once, and they may edit the same files while you work. There is no",
            "review step and no undo; commits you make are in their repository.",
            "These paths are read-only for you: " + paths[..<3].joined(separator: ", ") + ",",
            paths[3..<12].joined(separator: ", ") + ",",
            paths[12...].joined(separator: ", ") + ".",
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
