import Foundation
import Testing

@testable import AviaryKit

/// The trust of a browser step: `host` for the person's steps the daemon
/// writes, `guest-root` for the agent's steps the guest reports, never a person's step with
/// trust `guest-root`.
@Suite struct BrowserStepTrustTests {
    private let run = RunID(generator: ULIDGenerator())

    @Test func aGuestRootStepOfTheAgentRoundTrips() throws {
        var step = BrowserStep(actor: .agent, method: "Page.navigate", url: "https://a.example/")
        step.trust = .guestRoot
        let event = try #require(step.event(runId: run, at: 1))
        #expect(event.trust == .guestRoot)
        #expect(BrowserStep(event: event) == step)
    }

    /// Negative: a person's step with trust `guest-root` is neither written nor read.
    @Test func aGuestRootStepOfThePersonIsRefused() throws {
        var step = BrowserStep(actor: .person, method: "Page.navigate")
        step.trust = .guestRoot
        #expect(step.violation != nil)
        #expect(step.event(runId: run, at: 1) == nil)
        let host = try #require(
            BrowserStep(actor: .person, method: "Page.navigate").event(runId: run, at: 1))
        var forged = host
        forged.trust = .guestRoot
        #expect(BrowserStep(event: forged) == nil)
        forged.trust = .guest
        #expect(BrowserStep(event: forged) == nil)
    }
}
