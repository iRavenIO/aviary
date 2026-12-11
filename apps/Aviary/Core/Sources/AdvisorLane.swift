import AviaryKit
import Foundation

/// The Advisor lane of the timeline (amendment C45): one mark per step, a glyph and a plain word
/// per result. It stays so that the trace of an old run still shows its advisor events. Only the
/// result is shown; a step carries no content.
public enum AdvisorLane {
    public static let name = "Advisor"

    /// The result of each well-formed step, by event id.
    public static func results(events: [Event]) -> [Int: AdviceResult] {
        var results: [Int: AdviceResult] = [:]
        for event in events where event.kind == .advisor {
            if let step = AdvisorStep(event: event) { results[event.id] = step.result }
        }
        return results
    }

    public static func word(_ result: AdviceResult) -> String {
        switch result {
        case .shown: "Shown"
        case .accepted: "Accepted"
        case .dismissed: "Dismissed"
        case .applied: "Applied"
        case .undone: "Undone"
        case .fellBack: "Fell back"
        }
    }

    /// An SF Symbol per result.
    public static func symbol(_ result: AdviceResult) -> String {
        switch result {
        case .shown: "lightbulb"
        case .accepted: "checkmark"
        case .dismissed: "xmark"
        case .applied: "checkmark.circle"
        case .undone: "arrow.uturn.backward"
        case .fellBack: "arrow.down.circle"
        }
    }

    /// The key of the lane for VoiceOver: "Advisor: Shown, Accepted."
    public static func label(_ results: [AdviceResult]) -> String {
        let words = AdviceResult.allCases.filter(results.contains).map(word)
        return "Advisor: " + words.joined(separator: ", ") + "."
    }
}
