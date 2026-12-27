import AviaryKit
import Foundation
import Observation

/// The daemon calls of "Keep running". A protocol of its own, so a client
/// that does not show it needs no stub.
public protocol KeepRunningClient: Sendable {
    func runSettings(runId: String) async throws -> RunSettingsReply
    func setKeepRunning(runId: String, on: Bool, rule: RestartRule?) async throws -> RunSummary
    func stopRun(_ runId: String) async throws -> RunSummary
}

extension LiveDaemonClient: KeepRunningClient {
    public func setKeepRunning(runId: String, on: Bool, rule: RestartRule?) async throws
        -> RunSummary
    {
        try await perform(retry: false) {
            try await $0.setKeepRunning(runId: runId, on: on, rule: rule)
        }
    }
}

/// The words of "Keep running", one place for the panel, the sheet, the list and the tab.
public enum KeepRunningText {
    public static let title = "Keep running"
    public static let ruleTitle = "Restart rule"
    public static let notice =
        "This run stays up until you stop it or quit Aviary. It comes back when Aviary starts "
        + "again, and goes on with the conversation. It does not go to standby, so it keeps "
        + "using memory."
    /// The notice when the rule is `never`.
    public static let noticeNever =
        "This run stays up until you stop it or quit Aviary. It does not come back after a "
        + "restart. It does not go to standby, so it keeps using memory."
    static let loginHint =
        "Turn on Open at login in Settings so it comes back without you opening Aviary."

    /// The line under the notice while "Open at login" is off. The background service runs only
    /// while the app is open, so a kept run waits for the app. Nil when nothing comes back.
    public static func hint(openAtLogin: Bool, rule: RestartRule?) -> String? {
        openAtLogin || rule == .never ? nil : loginHint
    }
    /// What a person must know before relying on it (`RunRestarts.swift`).
    public static let limits =
        "It waits while less than 5 GB of disk is free. A start that fails is tried 5 times. "
        + "After 5 runs in a row that each lived less than 10 minutes it stays ended. "
        + "It does not come back if it was started with arguments for the agent or "
        + "with several folders, if the project folder was replaced, or if the settings were "
        + "opened in a way Aviary cannot hold back. Access you gave for the session is asked "
        + "again."
    public static let desktopReason = "The Claude Desktop run cannot keep running."
    public static let endedReason = "This run has ended. Turn it on for a run that is live."
    public static let lockedReason = "The policy locks this setting."
    public static let waiting = "This run comes back when Aviary starts again."
    public static let giveUp = "Do not bring back"
    public static let mark = "Keeps running"
    public static let changeFailed = "Keep running could not be changed."
    /// The title of the Desktop run, as the daemon sets it (`DesktopRun.label`).
    public static let desktopTitle = "Claude Desktop"

    public static func rule(_ rule: RestartRule) -> String {
        switch rule {
        case .afterRestart: "After a restart"
        case .always: "Also when it ends or crashes"
        case .never: "Never"
        }
    }

    /// The system symbol of the mark in the run list and the run's header.
    public static let symbol = "arrow.triangle.2.circlepath"

    /// True when the run carries the mark.
    public static func isMarked(_ run: RunSummary) -> Bool { run.keepRunning == true }

    /// True when the run has ended and waits for its restart: every other end takes the mark
    /// off.
    public static func isWaiting(_ run: RunSummary) -> Bool {
        isMarked(run) && run.state.isEnded
    }
}

/// What the "Keep running" card of one run shows and does. The daemon judges every change;
/// the card shows what its last answer or the last run list says.
@MainActor @Observable
public final class KeepRunningModel {
    public private(set) var run: RunSummary
    /// Who closed `run.keepRunning`; nil while it is open.
    public private(set) var keepLock: String?
    /// Who closed `run.restart`; nil while it is open.
    public private(set) var restartLock: String?
    public private(set) var isBusy = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "KeepRunning") }
    }

    @ObservationIgnored private let client: any KeepRunningClient

    public init(client: any KeepRunningClient, run: RunSummary) {
        self.client = client
        self.run = run
    }

    public func update(from run: RunSummary) { self.run = run }

    public var isOn: Bool { KeepRunningText.isMarked(run) }
    public var rule: RestartRule { run.restartRule ?? .afterRestart }
    public var isWaiting: Bool { KeepRunningText.isWaiting(run) }

    /// Why the switch is off limits; nil when it can be used.
    public var disabledReason: String? {
        if run.title == KeepRunningText.desktopTitle { return KeepRunningText.desktopReason }
        if run.state.isEnded { return KeepRunningText.endedReason }
        if keepLock != nil { return KeepRunningText.lockedReason }
        return nil
    }

    /// The daemon's note of a waiting run, such as that it waits for disk space.
    public var waitingNote: String { run.notes.last ?? KeepRunningText.waiting }

    public func load() async {
        // Unread settings leave the switch usable: the daemon refuses a locked key itself.
        guard !run.state.isEnded,
            let reply = try? await client.runSettings(runId: run.id)
        else { return }
        keepLock = Self.lock(.keepRunning, in: reply)
        restartLock = Self.lock(.restart, in: reply)
    }

    private static func lock(_ key: RunSettingKey, in reply: RunSettingsReply) -> String? {
        guard let row = reply.rows.first(where: { $0.key == key.rawValue }), row.isClosed else {
            return nil
        }
        return RunSettingsText.policyLine(id: row.policyId, version: row.policyVersion)
            ?? ClosedKeys.unnamedPolicy
    }

    public func set(on: Bool, rule: RestartRule? = nil) async {
        guard disabledReason == nil else { return }
        let rule = restartLock == nil ? rule : nil
        await perform { [client, run] in
            try await client.setKeepRunning(runId: run.id, on: on, rule: rule)
        }
    }

    /// Stops a waiting run, which takes its mark off for good.
    public func giveUp() async {
        guard isWaiting else { return }
        await perform { [client, run] in try await client.stopRun(run.id) }
    }

    private func perform(_ call: @escaping @Sendable () async throws -> RunSummary) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        do {
            run = try await call()
        } catch let error as AviaryError {
            errorText = EventRows.safe(error.message, limit: 400)
        } catch {
            errorText = KeepRunningText.changeFailed
        }
    }
}
