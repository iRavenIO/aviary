import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// The form the guest gets of each shipped agent. The tests of the guest's hooks run with these
/// files, so both sides are tested with the same bytes.
@Suite struct GuestAgentFormTests {
    @Test(arguments: ["claude-code", "codex"])
    func theFixtureIsWhatTheGuestGets(_ agent: String) throws {
        let agents = AgentDefinitionTests.bundledURL.deletingLastPathComponent()
        var root = agents
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let definition = try AgentDefinition.load(
            contentsOf: agents.appendingPathComponent("\(agent).json"))
        let form = GuestAgentForm(
            files: definition.files, hooks: definition.hooks, home: definition.home)
        let fixture = root.appendingPathComponent("tests/fixtures/agent-form/\(agent).json")
        let data = form.data()
        #expect(
            String(decoding: data, as: UTF8.self) + "\n"
                == (try String(contentsOf: fixture, encoding: .utf8)))
    }

    @Test func anAgentWithNothingToSaySaysSo() {
        #expect(GuestAgentForm(files: .none, hooks: nil).data() == Array("{}".utf8))
    }
}
