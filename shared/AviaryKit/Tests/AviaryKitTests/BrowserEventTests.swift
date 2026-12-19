import Foundation
import Testing

@testable import AviaryKit

/// The `browser` event (ruling R11) holds the five attributes of R11 and nothing else: a typed
/// or uploaded value can never be stored.
@Suite struct BrowserEventTests {
    private let run = RunID(generator: ULIDGenerator())

    private func stepEvent() throws -> Event {
        let step = BrowserStep(
            actor: .person, method: "Page.navigate", target: "ABC123",
            url: "https://example.com/a", detail: "clicked Sign in")
        return try #require(step.event(runId: run, at: 5))
    }

    @Test func aStepRoundTrips() throws {
        let event = try stepEvent()
        #expect(event.kind == .browser)
        #expect(event.source == .hostVM)
        #expect(event.trust == .host)
        #expect(event.summary == "Browser person Page.navigate")
        let back = try #require(BrowserStep(event: event))
        #expect(back.actor == .person)
        #expect(back.method == "Page.navigate")
        #expect(back.target == "ABC123")
        #expect(back.url == "https://example.com/a")
        #expect(back.detail == "clicked Sign in")
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(Set(attrs.keys) == BrowserStep.Key.all)
        let data = try JSONEncoder().encode(event)
        #expect(BrowserStep(event: try JSONDecoder().decode(Event.self, from: data)) == back)
    }

    /// Building from attributes drops `text` and `files`: the value of `Input.insertText` or
    /// `DOM.setFileInputFiles` is never stored.
    @Test func typedAndUploadedValuesAreDropped() throws {
        let step = try #require(
            BrowserStep(
                actor: .agent,
                attributes: [
                    "method": .string("Input.insertText"), "text": .string("hunter2"),
                    "files": .array([.string("/home/agent/secret.pdf")]),
                    "target": .string("T1"),
                ]))
        #expect(step.method == "Input.insertText" && step.target == "T1")
        let event = try #require(step.event(runId: run, at: 5))
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(attrs["text"] == nil && attrs["files"] == nil)
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        #expect(!json.contains("hunter2"))
    }

    @Test func anExtraFieldIsRefused() throws {
        for key in ["text", "files", "value", "note"] {
            var event = try stepEvent()
            guard case .object(var attrs)? = event.attrs else {
                Issue.record("no attrs")
                return
            }
            attrs[key] = .string("x")
            event.attrs = .object(attrs)
            #expect(BrowserStep(event: event) == nil, "key \(key)")
        }
    }

    @Test func aForgedEventIsRefused() throws {
        let good = try stepEvent()
        var trust = good
        trust.trust = .agent
        var source = good
        source.source = .guestSensor
        var summary = good
        summary.summary = "Browser agent Page.navigate"
        var blobs = good
        blobs.blobs = .object(["a": .string("b")])
        var status = good
        status.status = .error
        for event in [trust, source, summary, blobs, status] {
            #expect(BrowserStep(event: event) == nil)
        }
    }

    @Test func boundsAreKept() {
        #expect(BrowserStep(actor: .agent, method: "").event(runId: run, at: 1) == nil)
        #expect(BrowserStep(actor: .agent, method: "a;b").event(runId: run, at: 1) == nil)
        #expect(
            BrowserStep(actor: .agent, method: String(repeating: "a", count: 65))
                .event(runId: run, at: 1) == nil)
        #expect(
            BrowserStep(actor: .agent, method: "secret typed").event(runId: run, at: 1) != nil)
        #expect(
            BrowserStep(actor: .agent, method: "Page.reload", detail: "a\nb")
                .event(runId: run, at: 1) == nil)
        let longDetail = String(repeating: "d", count: 201)
        #expect(
            BrowserStep(actor: .agent, method: "Page.reload", detail: longDetail)
                .event(runId: run, at: 1) == nil)
        #expect(BrowserStep(actor: .agent, attributes: ["method": .int(3)]) == nil)
        #expect(BrowserStep(actor: .agent, attributes: [:]) == nil)
    }
}
