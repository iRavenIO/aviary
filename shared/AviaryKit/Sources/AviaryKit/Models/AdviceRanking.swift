import Foundation

/// The local model's part of the advice (rulings A2 to A4 of `context-stage4-plan.md`): it may
/// only pick which of the rules' suggestions is shown first. Three pure functions: the prompt,
/// the check of the answer, and the order.
public enum AdviceRanking {
    /// The longest prompt sent to the model, in bytes (ruling A3). A longer one is not sent.
    public static let maxPromptBytes = 2000

    /// The word the model gives when it picks no suggestion.
    public static let noneAnswer = "none"

    /// The fixed instruction at the start of every prompt. It holds no data of a run.
    public static let instruction = """
        You order advice about the context window of a coding agent. Each line below is one \
        suggestion: its id, then its signals as name=value. Pick the one suggestion that \
        matters most to show first. Answer with its id only, or with none.
        """

    /// The prompt for `suggestions`: the fixed instruction, then one line per suggestion with
    /// its id and its signals as names and numbers. Nil when it would be longer than
    /// `maxPromptBytes`, or when a suggestion names an act of the daemon. Nothing else of the
    /// run goes in: no task text, no tool result, nothing from the VM.
    public static func prompt(_ suggestions: [ContextSuggestion]) -> String? {
        var lines = [instruction]
        for suggestion in suggestions {
            guard !suggestion.id.isDaemonAct else { return nil }
            let signals = suggestion.signals.map { "\($0.name.rawValue)=\($0.value)" }
            lines.append(
                "- " + suggestion.id.rawValue
                    + (signals.isEmpty ? "" : ": " + signals.joined(separator: ", ")))
        }
        let text = lines.joined(separator: "\n")
        return text.utf8.count <= maxPromptBytes ? text : nil
    }

    /// The suggestion the model picked, or nil. Only an id in `among` that names no act of the
    /// daemon is used; `none`, an empty answer and any other text give nil. Spaces and line
    /// ends around the answer are ignored; the case must match.
    public static func pick(answer: String, among ids: [SuggestionID]) -> SuggestionID? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = SuggestionID(rawValue: text), !id.isDaemonAct, ids.contains(id) else {
            return nil
        }
        return id
    }

    /// `ids` with `first` moved to the front and the rest in the rules' order. Without `first`,
    /// or when `first` is not in `ids`, the order of the rules. The result always holds exactly
    /// the ids of `ids`.
    public static func order(_ ids: [SuggestionID], first: SuggestionID?) -> [SuggestionID] {
        guard let first, ids.contains(first) else { return ids }
        return [first] + ids.filter { $0 != first }
    }
}
