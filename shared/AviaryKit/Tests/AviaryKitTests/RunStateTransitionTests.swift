import Testing

@testable import AviaryKit

@Suite struct RunStateTransitionTests {
    private static let allowed: Set<String> = [
        "queued>starting", "starting>running", "running>completed",
        "queued>failed", "starting>failed", "running>failed",
        "queued>interrupted", "starting>interrupted", "running>interrupted",
        "running>paused", "paused>running", "paused>completed", "paused>failed",
        "paused>interrupted",
    ]

    @Test func exactlyTheMovesOfRulingsR12AndT12AreAllowed() {
        for from in RunState.allCases {
            for to in RunState.allCases {
                let expected = Self.allowed.contains("\(from.rawValue)>\(to.rawValue)")
                #expect(from.canMove(to: to) == expected, "\(from) to \(to)")
            }
        }
    }

    @Test func endStatesNeverMove() {
        for end in [RunState.completed, .failed, .interrupted] {
            for to in RunState.allCases { #expect(!end.canMove(to: to)) }
        }
    }
}
