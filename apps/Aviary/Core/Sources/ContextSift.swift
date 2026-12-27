import AviaryKit
import Foundation
import Observation

// Sift on the Context tab: what it left out in this run and the
// Apply of the suggestion about tool results.

/// The calls of the Context tab's Sift part. Tests use a fake.
public protocol ContextSiftClient: RunSettingsClient {
    func getRun(runId: String) async throws -> RunSummary
}

public enum ContextSiftText {
    public static let title = "Tool results are over half of this request."
    public static let offer =
        "Output sifting shortens long command output before the agent reads it."
    public static let apply = "Turn on for this project"
    public static let applyLabel = "Turn on output sifting for this project"
    public static let applied =
        "Output sifting is set to smart for this project. It counts for new runs."
    public static let failed = "Output sifting could not be turned on."

    public static func locked(_ policy: String) -> String {
        policy + ". Output sifting cannot be turned on here."
    }
}

/// What the suggestion about tool results offers.
public enum ContextSiftOffer: Equatable, Sendable {
    /// No button: no Sift for this agent, already smart, or the settings are not read.
    case none
    case apply
    /// The words that name the policy.
    case locked(String)
    case applied
}

@MainActor @Observable
public final class ContextSiftModel {
    public let runId: String
    public private(set) var sift: RunSiftSummary?
    public private(set) var row: RunSettingRow?
    public private(set) var isApplying = false
    public private(set) var didApply = false
    public private(set) var error: String? {
        didSet { AppLog.showed(error, on: "ContextSiftModel") }
    }
    private let client: any ContextSiftClient

    public init(runId: String, client: any ContextSiftClient) {
        self.runId = runId
        self.client = client
    }

    /// The share of the request above which the suggestion shows.
    public static let share = 0.5

    /// A call that fails keeps what was read before: the part is only extra information.
    public func refresh() async {
        if let run = try? await client.getRun(runId: runId) { sift = run.sift }
        if let reply = try? await client.runSettings(runId: runId) {
            row = reply.rows.first { $0.key == RunSettingKey.contextSift.rawValue }
        }
    }

    public var offer: ContextSiftOffer {
        if didApply { return .applied }
        // An agent with no Sift has no choices.
        guard let row, let choices = row.limits?.choices else { return .none }
        let current = row.locked ? row.value : (row.projectValue ?? row.value)
        if current == "smart" { return .none }
        if row.locked || !choices.contains("smart") {
            let line = RunSettingsText.policyLine(
                id: row.policyId, version: row.policyVersion, locked: row.locked, limited: true)
            return line.map { .locked($0) } ?? .none
        }
        return row.savable ? .apply : .none
    }

    /// Writes `run.context.sift: smart` for the run's project, as the Settings tab does.
    public func apply() async {
        guard offer == .apply, !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        error = nil
        do {
            try await client.setProjectSetting(
                runId: runId, key: RunSettingKey.contextSift.rawValue, value: "smart",
                values: nil)
            didApply = true
            await refresh()
        } catch let failure as AviaryError {
            error = failure.message
        } catch {
            self.error = ContextSiftText.failed
        }
    }
}

extension LiveDaemonClient: ContextSiftClient {
    public func getRun(runId: String) async throws -> RunSummary {
        try await perform { try await $0.getRun(runId) }
    }
}
