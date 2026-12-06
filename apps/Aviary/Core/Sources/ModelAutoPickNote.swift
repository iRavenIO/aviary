import AviaryKit
import Foundation

/// The model Aviary chose at the start of a run that asked for model Auto (amendment C69), read
/// from the run's `advisor` event, with its reason in plain words. The strict reader of
/// `AdvisorStep` lets only a valid model name and a known reason through.
public struct ModelAutoPickNote: Sendable, Equatable {
    public let model: String
    public let reason: ModelPickReason

    public init(model: String, reason: ModelPickReason) {
        self.model = model
        self.reason = reason
    }

    /// The newest model pick of `events`, or nil when the run did not ask for Auto.
    public init?(events: [Event]) {
        var newest: (id: Int, step: AdvisorStep)?
        for event in events where event.kind == .advisor {
            guard let step = AdvisorStep(event: event), step.domain == .model,
                step.suggestionId == .modelAtStart, step.result == .applied
            else { continue }
            if newest.map({ event.id > $0.id }) ?? true { newest = (event.id, step) }
        }
        guard let step = newest?.step, let model = step.model, let reason = step.reason else {
            return nil
        }
        self.init(model: model, reason: reason)
    }

    /// The line under the model: "Auto chose Sonnet: ...", with the short name.
    public var line: String { "Auto chose \(ModelName.short(model)): \(Self.text(reason))." }

    /// The reason in plain words: what Aviary looked at and what it does next (owner's
    /// request, 6 December 2026).
    public static func text(_ reason: ModelPickReason) -> String {
        switch reason {
        case .firstListed:
            "this project has no earlier run to learn from, so Aviary took the agent's first model"
        case .keptFromHistory: "the model of this project's last run"
        case .steppedUp: "one step costlier, as the last run did not finish"
        case .steppedDown: "one step cheaper, as the last runs finished with little context"
        case .chosenFromPrompt: "the model on this Mac chose it from the task"
        case .keptFromResumedRun: "kept from the run this one resumes"
        case .middleDefault:
            "this project has no earlier run, so Aviary starts at the middle price. "
                + "It moves up when a run does not finish and down after light runs"
        case .designTask: "the task asks for design or complex work"
        }
    }
}
