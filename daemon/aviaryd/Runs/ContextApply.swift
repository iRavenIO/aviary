import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

// The `apply` level of `auto.context` at the start of a run (rulings B1 to B4 of
// `docs/plans/context-stage4-plan.md`): the daemon may set the context size of a new run from
// the rules on the newest completed run of the same project and agent. The decision is here,
// with its inputs injected, so it is tested without a VM.

/// What the rules on an earlier run give to apply at a new run's start.
public struct ContextApplyChoice: Sendable, Equatable {
    /// The rules' suggestion; its action sets the context size to `tokens`.
    public var suggestion: ContextSuggestion
    public var tokens: Int
    /// The earlier run the rules read.
    public var sourceRun: RunID

    public init(suggestion: ContextSuggestion, tokens: Int, sourceRun: RunID) {
        self.suggestion = suggestion
        self.tokens = tokens
        self.sourceRun = sourceRun
    }
}

/// The daemon's part of the apply level: the candidate from the earlier run, and the record of
/// a size applied. The live conformance reads the database and writes the ledger.
public protocol RunContextApplying: Sendable {
    /// The rules' candidate from the newest completed run of `projectId` and `agentId`, with
    /// that run's events and frozen settings and the agent's `sizeRange`. Nil when there is no
    /// such run, its rules give no size, or anything cannot be read. It never throws: a failure
    /// here starts the run as without apply.
    func candidate(projectId: String, agentId: String, sizeRange: ClosedRange<Int>) async
        -> ContextApplyChoice?
    /// Records the size applied to `run` (ruling B4): one `advisor` event `applied` and a
    /// ledger record. A failure is not thrown: the run starts either way.
    func recordApplied(_ choice: ContextApplyChoice, run: RunID) async
}

public enum ContextApply {
    /// `auto.context` of a frozen configuration; `off` when absent or unknown.
    public static func level(of effectiveConfig: RecordJSON) -> AdviceLevel {
        guard case .object(let root) = effectiveConfig, case .object(let auto)? = root["auto"],
            case .string(let text)? = auto["context"]
        else { return .off }
        return AdviceLevel(rawValue: text) ?? .off
    }

    /// Ruling B2: every condition that does not need the earlier run. The level resolves to
    /// `apply`; no level sets `run.context.size` to a number (absent or `auto`); the start
    /// request names no size; the agent has a size control (`sizeArgs` and a range); and the
    /// person's own agent arguments (`run.agent.arguments` and the request's) hold no switch
    /// of `sizeArgs` (review L1: that is the person's size too). Returns the agent's range
    /// when all hold.
    public static func eligibleRange(
        level: AdviceLevel, resolvedSize: String?, requestSize: String?,
        personArguments: [String], context: AgentDefinition.Context?
    ) -> ClosedRange<Int>? {
        guard level == .apply, resolvedSize == nil || resolvedSize == ContextChecks.auto,
            requestSize == nil, let context, context.sizeArgs != nil,
            let range = context.sizeRange,
            !AgentDefinition.Context.holdsSwitch(personArguments, of: context.sizeSwitches)
        else { return nil }
        return range
    }

    /// The size a new run starts with under the apply level, and the choice to record; nil
    /// when nothing is applied. The size goes through `contextStart` as if the person had set
    /// it for this run, so the same checks of the configuration's and the agent's range apply;
    /// a refusal there applies nothing and never fails the start.
    public static func choose(
        config: FrozenRunConfig, request: StartRunRequest, launch: RunAgentLaunch,
        projectId: String, source: (any RunContextApplying)?, autoModel: Bool = false
    ) async -> (choice: ContextApplyChoice, start: RunAgentLaunch.ContextStart)? {
        // Amendment C76: with the Auto model the context size is Auto too, so the run is
        // treated as under the apply level whatever `auto.context` says.
        guard let source,
            let range = eligibleRange(
                level: autoModel ? .apply : level(of: config.effectiveConfig),
                resolvedSize: config.contextSize,
                requestSize: request.contextSize,
                personArguments: config.agentArguments + request.arguments,
                context: launch.context),
            let choice = await source.candidate(
                projectId: projectId, agentId: request.agentId, sizeRange: range),
            case .setContextSize(let tokens)? = choice.suggestion.action,
            tokens == choice.tokens, range.contains(tokens),
            let start = try? launch.contextStart(
                size: String(tokens), model: config.agentModel, fromRun: true),
            start.size == String(tokens)
        else { return nil }
        return (choice, start)
    }
}
