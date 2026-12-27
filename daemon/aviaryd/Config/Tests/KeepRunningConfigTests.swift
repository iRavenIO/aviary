import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// `run.keepRunning` and `run.restart`, levels P and R.
@Suite struct KeepRunningConfigTests {
    typealias L = LoaderTests

    static func problems(_ run: String) throws -> [String] {
        let document = try SchemaPassTests.json(
            """
            {"schema": 1, "kind": "Project",
             "project": {"id": "web-app", "name": "web-app", "path": "Projects/web-app"},
             "run": \(run)}
            """)
        return SchemaPass.check(document).map(\.keyPath).filter { $0.hasPrefix("run.") }
    }

    @Test func theDefaultsAreOffAndAfterRestart() throws {
        let config = try L.resolve(L.load(try L.validFiles())).config
        #expect(config.run.keepRunning == false)
        #expect(config.run.restart?.rawValue == "after-restart")
        #expect(config.origins["run.keepRunning"]?.level == .default)
    }

    @Test func theSchemaTakesEachRuleAlsoWithoutKeepRunning() throws {
        for rule in ["after-restart", "always", "never"] {
            #expect(try Self.problems(#"{"restart": "\#(rule)"}"#) == [])
        }
        #expect(try Self.problems(#"{"keepRunning": true}"#) == [])
    }

    @Test func theSchemaRefusesOtherValues() throws {
        #expect(try Self.problems(#"{"restart": "sometimes"}"#) == ["run.restart"])
        #expect(try Self.problems(#"{"keepRunning": "yes"}"#) == ["run.keepRunning"])
    }

    @Test func theGlobalLevelIsRefused() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Global", "run": {"keepRunning": true}}"#)
        #expect(SchemaPass.check(document).map(\.keyPath) == ["run.keepRunning"])
    }
}
