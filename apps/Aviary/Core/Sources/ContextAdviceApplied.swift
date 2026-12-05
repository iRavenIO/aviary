import AviaryKit
import Foundation

/// A context size Aviary applied at the run's start (ruling B1), read from the run's `advisor`
/// events: an `applied` step, and a later `undone` step of the same suggestion when it was undone.
public struct ContextAppliedSize: Sendable, Equatable {
    public let suggestionId: SuggestionID
    /// The run's context size in tokens, from the start record.
    public let size: Int
    /// True when a later `undone` step of the same suggestion exists.
    public let undone: Bool

    public init(suggestionId: SuggestionID, size: Int, undone: Bool) {
        self.suggestionId = suggestionId
        self.size = size
        self.undone = undone
    }

    /// The newest `applied` step and its state; nil when the run has none, or when the start
    /// record holds no size as a number.
    public static func read(events: [Event], startSize: String?) -> ContextAppliedSize? {
        var steps: [(id: Int, step: AdvisorStep)] = []
        for event in events where event.kind == .advisor {
            // Review M1: the act at the act mark is also `applied`, but it is no size and
            // cannot be undone.
            if let step = AdvisorStep(event: event), !step.suggestionId.isDaemonAct {
                steps.append((event.id, step))
            }
        }
        guard let applied = steps.filter({ $0.step.result == .applied }).max(by: { $0.id < $1.id }),
            let text = startSize, let size = Int(text), size > 0
        else { return nil }
        let id = applied.step.suggestionId
        let undone = steps.contains {
            $0.step.result == .undone && $0.step.suggestionId == id && $0.id > applied.id
        }
        return ContextAppliedSize(suggestionId: id, size: size, undone: undone)
    }
}

extension ContextSuggestionText {
    public static let modelOrdered = "Ordered by the model on this Mac."
    public static let modelFellBack =
        "The model on this Mac gave no order. This is the order of the rules."
    public static let undoTitle = "Undo"
    public static let undoHint =
        "Undo sets auto.context to suggest for this project. This run keeps its size until it ends."
    public static let undoneLine = "Undone. Later runs of this project start with the size you set."
    public static let undoNotDone = "The daemon did not undo it."
    public static let undoNoAnswer = "The daemon did not answer."

    public static func appliedLine(size: Int) -> String {
        "Aviary set the context size of this run to \(SessionText.tokens(Int64(size))), from the "
            + "numbers of the last completed run."
    }
}
