import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// `run.maxMinutes`: 1 to 1440 in the Global file, the Project file and
/// the policy.
@Suite struct MaxMinutesConfigTests {
    typealias T = PrecedenceFoldTests
    typealias P = PolicyFoldTests

    private static func problems(_ kind: String, _ value: String) throws -> [String] {
        let head =
            switch kind {
            case "Project":
                #""project": {"id": "web-app", "name": "web-app", "path": "Projects/web-app"},"#
            default: ""
            }
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "\#(kind)", \#(head) "run": {"maxMinutes": \#(value)}}"#)
        return SchemaPass.check(document).map(\.keyPath).filter { $0.hasPrefix("run.") }
    }

    private static func policyProblems(_ section: String, _ value: String) throws -> [String] {
        let text =
            #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "\#(section)": "#
            + #"{"run": {"maxMinutes": \#(value)}}}"#
        let node = try NodeBuilder.json(text, file: P.policyFile)
        let parsed = PolicyDocument.parse(node, file: P.policyFile)
        return (try SchemaPass.check(SchemaPassTests.json(text)) + parsed.diagnostics).map(
            \.keyPath)
    }

    /// Security negative test: no file can set a limit out of 1 to 1440.
    @Test(arguments: ["0", "-1", "1441", "1.5", "\"60\"", "true", "99999999999999999999"])
    func aValueOutOfRangeIsRefusedInEachFile(value: String) throws {
        #expect(try Self.problems("Global", value) == ["run.maxMinutes"])
        #expect(try Self.problems("Project", value) == ["run.maxMinutes"])
        for section in ["force", "defaults"] {
            #expect(
                try Self.policyProblems(section, value).contains("\(section).run.maxMinutes"))
        }
    }

    @Test(arguments: ["1", "120", "1440"])
    func aValueInRangeIsTakenInEachFile(value: String) throws {
        #expect(try Self.problems("Global", value) == [])
        #expect(try Self.problems("Project", value) == [])
        #expect(try Self.policyProblems("force", value) == [])
        #expect(try Self.policyProblems("defaults", value) == [])
    }

    @Test func nothingSetsItByDefault() throws {
        let config = try LoaderTests.resolve(LoaderTests.load(try LoaderTests.validFiles())).config
        #expect(config.run.maxMinutes == nil)
    }

    /// Security negative test: a Project file cannot pass the policy, forced or limited.
    @Test func aProjectCannotPassThePolicy() throws {
        let path = T.path("run.maxMinutes")
        let levels = [
            try T.level(.global, #"{"run": {"maxMinutes": 30}}"#),
            try T.level(.project, #"{"run": {"maxMinutes": 1440}}"#),
        ]
        #expect(PrecedenceFold.fold(levels, policy: nil).value(at: path)?.int == 1440)
        let forced = PrecedenceFold.fold(
            levels, policy: try P.policy(force: #"{"run": {"maxMinutes": 60}}"#))
        #expect(forced.value(at: path)?.int == 60)
        let limited = PrecedenceFold.fold(
            levels, policy: try P.policy(allow: #"{"run.maxMinutes": {"max": 60}}"#))
        #expect(limited.value(at: path)?.int == 30)
        #expect(P.refused(limited, "run.maxMinutes").map(\.level) == [.project])
    }
}
