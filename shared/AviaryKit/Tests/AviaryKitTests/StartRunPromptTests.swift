import Foundation
import Testing

@testable import AviaryKit

/// The task text of a start request and the model `auto` (amendment C69, protocol 32).
@Suite struct StartRunPromptTests {
    private func request(prompt: RunPrompt?, model: String? = nil) -> StartRunRequest {
        StartRunRequest(
            agentId: "claude-code", projectRoot: "/tmp/p", workingFolder: "/tmp/p",
            model: model, prompt: prompt)
    }

    @Test func aPromptRoundTripsAsAPlainString() throws {
        let prompt = try #require(RunPrompt("-fix the tests\nthen stop"))
        let data = try JSONEncoder().encode(request(prompt: prompt))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["prompt"] as? String == "-fix the tests\nthen stop")
        let back = try JSONDecoder().decode(StartRunRequest.self, from: data)
        #expect(back.prompt == prompt)
    }

    /// An older client sends no `prompt` key; its request still decodes.
    @Test func anOldRequestWithoutPromptDecodes() throws {
        var data = try JSONEncoder().encode(request(prompt: nil))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "prompt")
        #expect(object["prompt"] == nil)
        data = try JSONSerialization.data(withJSONObject: object)
        let back = try JSONDecoder().decode(StartRunRequest.self, from: data)
        #expect(back.prompt == nil)
        #expect(back.agentId == "claude-code")
    }

    @Test func thePromptAtTheLimitIsAccepted() {
        #expect(RunPrompt(String(repeating: "a", count: RunPrompt.maxBytes)) != nil)
        // Multi-byte text counts in bytes.
        let pair = String(repeating: "é", count: RunPrompt.maxBytes / 2)
        #expect(RunPrompt(pair) != nil)
    }

    /// Negative: a larger, empty or NUL prompt is refused when made and when decoded.
    @Test func aBadPromptIsRefused() throws {
        let tooLarge = String(repeating: "a", count: RunPrompt.maxBytes + 1)
        let multiByteTooLarge = String(repeating: "é", count: RunPrompt.maxBytes / 2 + 1)
        for text in [tooLarge, multiByteTooLarge, "", "a\u{0}b"] {
            #expect(RunPrompt(text) == nil)
            #expect(throws: AviaryError.self) { try RunPrompt.parse(text) }
            let good = try JSONEncoder().encode(request(prompt: RunPrompt("x")))
            var object = try #require(
                JSONSerialization.jsonObject(with: good) as? [String: Any])
            object["prompt"] = text
            let bad = try JSONSerialization.data(withJSONObject: object)
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(StartRunRequest.self, from: bad)
            }
        }
    }

    @Test func theModelAutoIsAsked() throws {
        #expect(request(prompt: nil, model: "auto").asksForAutoModel)
        #expect(!request(prompt: nil, model: "sonnet").asksForAutoModel)
        #expect(!request(prompt: nil).asksForAutoModel)
        let data = try JSONEncoder().encode(request(prompt: nil, model: StartRunRequest.autoModel))
        let back = try JSONDecoder().decode(StartRunRequest.self, from: data)
        #expect(back.model == "auto")
    }
}
