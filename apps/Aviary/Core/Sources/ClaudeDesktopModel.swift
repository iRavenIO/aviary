import AviaryKit
import Foundation
import Observation

/// The Claude Desktop section of Settings (desktop SSH plan, D8): the switch that makes
/// `Host aviary` known to Claude Desktop, the folders the Desktop run shares, and the state of
/// that run. The files, the daemon and the clock are injected, so tests touch none of them.
@MainActor @Observable
public final class ClaudeDesktopModel {
    /// The switch as the person sees it.
    public enum Status: Equatable, Sendable {
        case on, off, needsRepair

        public var word: String {
            switch self {
            case .on: "On"
            case .off: "Off"
            case .needsRepair: "Needs repair"
            }
        }
    }

    /// The Desktop run in the run list.
    public enum RunState: Equatable, Sendable {
        case notRunning, running, standby

        public var word: String {
            switch self {
            case .notRunning: "Not running"
            case .running: "Running"
            case .standby: "On standby"
            }
        }
    }

    /// The one step left after the switch is on, as the Copy button copies it.
    public static let nextStep =
        "In Claude Desktop: Code tab, New session, Runs on, Add SSH connection, host aviary"
    /// What Claude Desktop does not do in Aviary.
    public static let limits =
        "Claude Desktop's Chat tab runs at Anthropic, not in Aviary; only Code tab sessions run "
        + "here. Plugins that need sign-in do not work here."
    /// What the sheet says before the switch goes on.
    public static let confirmText =
        "Turning this on changes two things on this Mac. One Include line is added at the top of "
        + "~/.ssh/config, between marked comments, and a file with the connection is written in "
        + "~/.aviary/ssh. Nothing else in ~/.ssh/config changes. Turning it off removes both.\n\n"
        + "The agent can change the real files in the shared folders. There is no undo for the "
        + "Desktop run, only a list of what changed at the end. Protected files are read-only. "
        + "This stops mistakes, not an agent that tries to get around it: use it only with an "
        + "agent you trust."

    public private(set) var status: Status = .off
    public private(set) var roots: [String] = []
    /// True when the person's own list (`desktop.json`) is in force.
    public private(set) var customRoots = false
    /// The folders left out, with the reason for each.
    public private(set) var skippedRoots: [DesktopSkippedFolder] = []
    /// True when the lists are those of the running Desktop run, false for a quick check.
    public private(set) var rootsFromRunningRun = false
    /// The folders Claude Desktop can always change (desktop SSH plan, 9.4).
    public private(set) var writableFolders: [String] = []
    /// The text of a failed load of the folders, or nil.
    public private(set) var rootsLoadError: String?
    public private(set) var isWorking = false
    /// The one line about the last action, and its tone.
    public private(set) var message: String?
    public private(set) var messageTone: ActionTone = .notice
    /// Whether the sheet that explains the change is open.
    public var confirming = false

    @ObservationIgnored private let setup: DesktopSSHSetup
    @ObservationIgnored private let client: (any DesktopClient)?
    @ObservationIgnored private let executable: String?

    /// `executable` is the path of the `aviary` command line program that the connection runs
    /// as its ProxyCommand; nil when it cannot be found.
    public init(setup: DesktopSSHSetup, client: (any DesktopClient)?, executable: String?) {
        self.setup = setup
        self.client = client
        self.executable = executable
    }

    // MARK: Reading

    /// The state of the Desktop run in `runs`: the run titled "Claude Desktop" that is still
    /// active. A paused run is on standby.
    public static func runState(_ runs: [RunSummary]) -> RunState {
        guard let run = desktopRun(runs) else { return .notRunning }
        return run.state == .paused ? .standby : .running
    }

    /// The Desktop run that is still active, if any.
    public static func desktopRun(_ runs: [RunSummary]) -> RunSummary? {
        runs.first { $0.title == Self.runLabel && Formatting.isActive($0.state) }
    }

    /// The name the run list shows for the Desktop run (the daemon sets it).
    public static let runLabel = "Claude Desktop"

    /// Reads the switch from the files and the folders from the daemon.
    public func refresh() async {
        status = readStatus()
        await loadRoots()
    }

    private func readStatus() -> Status {
        switch try? setup.status() {
        case .enabled: .on
        case .notEnabled: .off
        case .damaged, nil: .needsRepair
        }
    }

    private func loadRoots() async {
        guard let client else {
            rootsLoadError = Self.noDaemon
            return
        }
        do {
            let reply = try await client.desktopRoots()
            roots = reply.roots
            customRoots = reply.custom
            skippedRoots = reply.skipped
            rootsFromRunningRun = reply.running
            writableFolders = reply.writable
            rootsLoadError = nil
        } catch {
            rootsLoadError = Self.describe(error)
        }
    }

    // MARK: Switch

    /// The switch was pressed to turn on: the sheet comes first.
    public func askToEnable() { confirming = true }

    /// Cancel on the sheet.
    public func cancelEnable() { confirming = false }

    /// "Turn on" on the sheet: the same enable as `aviary desktop enable`.
    public func confirmEnable() async {
        confirming = false
        await enable(success: "Aviary is now in Claude Desktop's list of hosts.")
    }

    /// "Repair": writes the connection and the include again.
    public func repair() async {
        await enable(success: "Repaired.")
    }

    private func enable(success: String) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard let client, let executable else {
            fail(
                client == nil ? Self.noDaemon : "The aviary program was not found next to the app.")
            status = readStatus()
            return
        }
        do {
            let keyPath = try await client.sshKeyPath()
            guard
                let block = SSHHostBlock.make(
                    runId: "desktop", isDesktop: true, executable: executable, keyPath: keyPath)
            else {
                fail("The connection cannot be written: a path has a character SSH cannot take.")
                status = readStatus()
                return
            }
            try setup.enable(block: block)
            status = readStatus()
            say(success, .success)
        } catch {
            status = readStatus()
            fail(Self.describe(error))
        }
    }

    /// The switch was pressed to turn off.
    public func disable() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try setup.disable()
            status = readStatus()
            say("Turned off. The Desktop run ends when its last connection closes.", .success)
        } catch {
            status = readStatus()
            fail(Self.describe(error))
        }
    }

    // MARK: Folders

    /// The text an Edit sheet starts with: one path a line.
    public var rootsText: String { roots.joined(separator: "\n") }

    /// The list of paths in `text`: one a line, blank lines dropped, `~` expanded.
    public func parseRoots(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line in
                if line == "~" { return setup.home }
                if line.hasPrefix("~/") { return setup.home + String(line.dropFirst(1)) }
                return line
            }
    }

    /// Saves the list in `text` through the daemon. An empty list returns to the default.
    /// Returns nil when saved, else the daemon's own message, which the sheet shows.
    public func saveRoots(_ text: String) async -> String? {
        guard let client else { return Self.noDaemon }
        do {
            let reply = try await client.setDesktopRoots(parseRoots(text))
            roots = reply.roots
            customRoots = reply.custom
            skippedRoots = reply.skipped
            rootsFromRunningRun = reply.running
            writableFolders = reply.writable
            rootsLoadError = nil
            say("Saved. The folders count when the Desktop run starts next.", .success)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// Remove on a row of "Folders Claude Desktop can always change". The folder is read-only
    /// again from the next start of the Desktop run; a running one keeps what it was given.
    public func removeWritable(_ path: String) async {
        guard let client else {
            fail(Self.noDaemon)
            return
        }
        do {
            let reply = try await client.removeDesktopWritable(path)
            writableFolders = reply.writable
            say(
                "Removed. The folder is read-only again when the Desktop run starts next.",
                .success)
        } catch {
            fail(Self.describe(error))
        }
    }

    // MARK: Text

    private static let noDaemon = "Aviary's background service is not running."

    private func say(_ text: String, _ tone: ActionTone) {
        message = text
        messageTone = tone
    }

    private func fail(_ text: String) { say(text, .failure) }

    static func describe(_ error: Error) -> String {
        if let error = error as? AviaryError { return error.message }
        return "\(error)"
    }
}
