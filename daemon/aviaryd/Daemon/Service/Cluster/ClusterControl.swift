import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryRemote
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation

/// What `DaemonAPI` can do with a run on a cluster.
struct ClusterRunControl: RunControlling {
    let runs: ClusterRuns
    let questions: ClusterQuestions

    static func notThere() -> AviaryError {
        AviaryError(.invalidState, message: "A run on a cluster does not offer this.")
    }

    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch { throw Self.notThere() }

    func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
        try await runs.attach(id.rawValue)
    }

    func openSSH(_ id: RunID) async throws(AviaryError) -> any GuestConnection {
        throw Self.notThere()
    }
    func openDesktopSSH() async throws(AviaryError) -> any GuestConnection { throw Self.notThere() }
    func stop(_ id: RunID) async throws(AviaryError) { try await runs.stop(id.rawValue) }
    func pause(_ id: RunID) async throws(AviaryError) { throw Self.notThere() }

    func isStandby(_ id: RunID) async -> Bool { await runs.run(id.rawValue)?.standbySince != nil }

    func setLivePermissionMode(_ id: RunID, _ target: AgentLiveMode) async -> (
        asked: AgentLiveMode?, refusal: String?
    ) {
        do {
            try await runs.control(id.rawValue, "mode", target.rawValue)
            return (target, nil)
        } catch { return (nil, error.message) }
    }

    func resumeRefusals(_ runs: [Run]) async -> [RunID: String] {
        var out: [RunID: String] = [:]
        for run in runs where run.state.isEnded {
            out[run.id] = "A run on a cluster cannot be resumed from this Mac yet."
        }
        return out
    }

    var activeRuns: [RunID] {
        get async {
            await runs.all().filter { !$0.isEnded }.compactMap { RunID(rawValue: $0.id) }
        }
    }

    func recover() async throws(AviaryError) -> [RunID] { [] }

    /// The rows and the folder are gone already; this takes the key of the line and the rest.
    func runDeleted(_ id: RunID) async {
        questions.end(id.rawValue)
        let state = await runs.run(id.rawValue)?.folder?.state
        do { try await runs.forget(id.rawValue) } catch { return }
        if let state { try? FileManager.default.removeItem(atPath: state) }
    }

    // A run on a cluster goes on without this Mac, so the end of the daemon or of a client ends none.
    func stopForShutdown(_ id: RunID) async throws(AviaryError) {}
    func stopForLostClient(_ id: RunID) async throws(AviaryError) {}
}

struct ClusterAccess: AccessRequestServing {
    let runs: ClusterRuns
    let questions: ClusterQuestions

    func open(run: RunID?) async -> [AccessRequest] {
        guard let run, let kept = await runs.run(run.rawValue) else { return [] }
        return questions.open(kept, await runs.now(kept.id))
    }

    func answer(run: RunID, id: String, answer: AccessAnswer) async throws(AviaryError)
        -> AccessRequest?
    {
        guard let kept = await runs.run(run.rawValue) else { return nil }
        return try await questions.answer(kept, runs, id: id, answer: answer)
    }
}

/// The rules of a run on a cluster. They change in the run only and never in a file of this Mac.
struct ClusterAllow: AllowRuleAdding {
    let runs: ClusterRuns
    let policy: @Sendable () -> PolicyDocument?

    private func settings(_ run: Run) async -> ClusterSettings {
        ClusterSettings(await runs.run(run.id.rawValue)?.settings ?? Data())
    }

    private func change(_ run: Run, _ data: Data) async throws(AviaryError) {
        guard !run.state.isEnded else {
            throw AviaryError(
                .invalidState, message: "The rules of a run on a cluster change only while it runs."
            )
        }
        _ = try await runs.change(run.id.rawValue, settings: data)
    }

    /// A policy of this Mac was folded into the settings at the start. Here is nothing that could
    /// fold it again, so nothing is opened while there is one.
    private func opens() throws(AviaryError) {
        guard policy() == nil else {
            throw AviaryError(
                .invalidState,
                message:
                    "This Mac has a policy. While a run on a cluster is running, its rules can only be taken away."
            )
        }
    }

    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    {
        try opens()
        try await change(run, try Self.made { try await self.settings(run).adding(written) })
        return AllowRuleReply(runId: run.id.rawValue, ruleId: written.id ?? "", file: "")
    }

    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        guard let data = try await Self.made({ try await self.settings(run).removing(ruleId) })
        else {
            throw AviaryError(.notFound, message: "The run has no such rule.")
        }
        try await change(run, data)
        return RemoveRuleReply(runId: run.id.rawValue, ruleId: ruleId)
    }

    private static func made<T: Sendable>(_ body: @Sendable () async throws -> T)
        async throws(AviaryError) -> T
    {
        do { return try await body() } catch {
            throw AviaryError(.internal, message: "The rules could not be written down.")
        }
    }

    func policy(run: Run) async throws(AviaryError) -> RunPolicyReply {
        let settings = await settings(run)
        return RunPolicyReply(
            live: !run.state.isEnded, profile: run.profile, networkMode: settings.mode,
            rules: settings.rules.map { rule in
                var rule = rule
                rule.removable = !run.state.isEnded
                return rule
            }, credentialSlots: [], filesystemMode: run.filesystemMode, changeApplyMode: .manual,
            agentPermissionMode: settings.skipsPermissions ? .skip : .ask,
            networkModeChangeable: !run.state.isEnded, agentModel: settings.text("run.agent.model"),
            agentEffort: settings.text("run.agent.effort"))
    }

    func setNetworkMode(_ mode: NetworkMode, run: Run) async throws(AviaryError)
        -> SetNetworkModeReply
    {
        guard mode != .agentMcp else { throw ClusterRunControl.notThere() }
        if mode != .blocked { try opens() }
        let data = try await Self.made {
            try ClusterSettings.change(ClusterSettings.mode, .string(mode.rawValue))
        }
        try await change(run, data)
        return SetNetworkModeReply(runId: run.id.rawValue, mode: mode)
    }

    func networkMode(run: Run) async -> NetworkMode { await settings(run).mode }

    func setAgentPermissions(_ mode: AgentPermissionMode, run: Run) async throws(AviaryError)
        -> SetAgentPermissionsReply
    {
        guard let live = AgentLiveMode(setting: mode), !run.state.isEnded else {
            throw ClusterRunControl.notThere()
        }
        if mode == .skip { try opens() }
        // `DaemonAPI` asks the running agent next, by way of `setLivePermissionMode`.
        return SetAgentPermissionsReply(runId: run.id.rawValue, mode: mode, liveAsked: live)
    }
}
