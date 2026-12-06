import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The model Auto chose, read from the run's `advisor` event (amendment C69).
@Suite struct ModelAutoPickNoteTests {
    static let run = RunID(generator: ULIDGenerator())

    static func event(_ step: AdvisorStep, id: Int) throws -> Event {
        var event = try #require(step.event(runId: run, at: 5))
        event.id = id
        return event
    }

    static func pick(_ model: String, _ reason: ModelPickReason) -> AdvisorStep {
        AdvisorStep(
            domain: .model, suggestionId: .modelAtStart, result: .applied, model: model,
            reason: reason)
    }

    @Test func theNewestPickIsRead() throws {
        let events = [
            try Self.event(Self.pick("opus", .firstListed), id: 1),
            try Self.event(Self.pick("sonnet", .keptFromResumedRun), id: 2),
        ]
        let note = try #require(ModelAutoPickNote(events: events))
        #expect(note == ModelAutoPickNote(model: "sonnet", reason: .keptFromResumedRun))
        #expect(note.line == "Auto chose sonnet: kept from the run this one resumes.")
    }

    @Test func otherAdvisorStepsAndNoEventsGiveNothing() throws {
        #expect(ModelAutoPickNote(events: []) == nil)
        let context = AdvisorStep(
            domain: .context, suggestionId: .passedWarnMark, result: .shown)
        #expect(ModelAutoPickNote(events: [try Self.event(context, id: 1)]) == nil)
    }

    /// Security negative test: an event whose model name is not valid is not shown.
    @Test func aBadModelNameIsNotShown() throws {
        var event = try Self.event(Self.pick("opus", .firstListed), id: 1)
        guard case .object(var attrs)? = event.attrs else {
            Issue.record("no attributes")
            return
        }
        attrs["model"] = .string("-x\nrm")
        event.attrs = .object(attrs)
        #expect(ModelAutoPickNote(events: [event]) == nil)
    }

    @Test func everyReasonHasText() {
        for reason in ModelPickReason.allCases {
            #expect(!ModelAutoPickNote.text(reason).isEmpty)
        }
    }
}
