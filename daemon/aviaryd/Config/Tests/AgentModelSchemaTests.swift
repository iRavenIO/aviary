import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Amendment C33: `run.agent.model` and `run.agent.effort` follow a strict pattern in the
/// schema, so a project file with a value that could become an option or a second argument is
/// reported with its line before any run reads it.
@Suite struct AgentModelSchemaTests {
    private func problems(_ key: String, _ value: String) throws -> [String] {
        let object: [String: Any] = [
            "schema": 1, "kind": "Project",
            "project": ["id": "web-app", "name": "web-app", "path": "Projects/web-app"],
            "run": ["agent": [key: value]],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let document = try SchemaPassTests.json(String(decoding: data, as: UTF8.self))
        return SchemaPass.check(document).filter { $0.keyPath == "run.agent.\(key)" }.map(\.problem)
    }

    @Test func validValuesPass() throws {
        for key in ["model", "effort"] {
            for value in ["opus", "claude-opus-4-1[1m]", "high", String(repeating: "a", count: 64)]
            {
                #expect(try problems(key, value).isEmpty, "\(key) \(value)")
            }
        }
    }

    /// Security negative test.
    @Test func badValuesAreReported() throws {
        let bad = [
            "", "-x", "--model=opus", "a b", "a=b", "opus\n", "op\0us", "$(id)", "a;b", "`id`",
            String(repeating: "a", count: 65), "\u{043E}pus", "\u{FF4F}pus", "\u{2013}x",
        ]
        for key in ["model", "effort"] {
            for value in bad {
                let found = try problems(key, value)
                #expect(
                    found.contains { $0.contains("does not match the pattern") },
                    "\(key) \(value.debugDescription): \(found)")
            }
        }
    }
}
