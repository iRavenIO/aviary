import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The revision-1 keys of spec 13.6 and test CF-9, with the replacements of ruling Q7.
/// Fixtures: `tests/fixtures/config/version-gate/legacy/`, one per key.
@Suite struct LegacyKeyTests {
    /// Fixture name, the key path it holds, and the expected hint.
    static let cases: [(fixture: String, keyPath: String, replacement: String, hint: String)] = [
        (
            "changes-autoApprove", "changes.autoApprove", "run.changes.apply",
            "use run.changes.apply"
        ),
        (
            "changes-autoApplyTiming", "changes.autoApplyTiming", "run.changes.apply",
            "use run.changes.apply"
        ),
        (
            "changes-reviewTiming", "changes.reviewTiming", "run.changes.review",
            "use run.changes.review"
        ),
        (
            "projects-autoApprove", "projects.web-app-91c2e0.autoApprove", "run.changes.apply",
            "use run.changes.apply in ~/.aviary/projects/web-app-91c2e0/config.yaml"
        ),
        ("vm-defaultGuest", "vm.defaultGuest", "image.os", "use image.os"),
    ]

    @Test func theTableHoldsTheFiveKeysOfSpec13Point6() {
        #expect(
            LegacyKeys.keys.map(\.path) == [
                "changes.autoApprove", "changes.autoApplyTiming", "changes.reviewTiming",
                "projects.<id>.autoApprove", "vm.defaultGuest",
            ])
        #expect(
            LegacyKeys.keys.map(\.replacement) == [
                "run.changes.apply", "run.changes.apply", "run.changes.review",
                "run.changes.apply", "image.os",
            ])
    }

    @Test func everyKeyHasAFixture() {
        #expect(VersionGateTests.fixtureNames("legacy") == Self.cases.map(\.fixture).sorted())
    }

    @Test(arguments: 0..<cases.count)
    func aRevisionOneKeyIsRefusedWithItsReplacement(index: Int) throws {
        let item = Self.cases[index]
        let root = try VersionGateTests.node("legacy", item.fixture)
        let diagnostics = LegacyKeys.check(root)
        #expect(diagnostics.count == 1)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostic.keyPath == item.keyPath)
        #expect(diagnostic.problem == "a revision-1 key, replaced by \(item.replacement)")
        #expect(diagnostic.hint == item.hint)
        #expect(diagnostic.severity == .error)
    }

    @Test func theKeyIsReportedAtTheKeyWithItsFix() {
        let b = NodeBuilder.self
        let root = b.mapping([
            b.entry("schema", b.int(1, at: b.mark(1, 9))),
            b.entry("kind", b.string("Global", at: b.mark(2, 7))),
            b.entry(
                "changes",
                b.mapping(
                    [b.entry("autoApprove", b.bool(true, at: b.mark(4, 16)), keyAt: b.mark(4, 3))],
                    at: b.mark(4, 3)),
                keyAt: b.mark(3, 1)),
        ])
        #expect(
            LegacyKeys.check(root).map { $0.render(homeDirectory: "/Users/nobody") } == [
                "/test/config.yaml:4:3: error: changes.autoApprove: a revision-1 key, replaced by"
                    + " run.changes.apply\n  hint: use run.changes.apply"
            ])
    }

    @Test func onlyTheRevisionOnePlaceCounts() throws {
        // The same names elsewhere are not revision-1 keys; the schema pass handles them.
        let root = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Global",
             "run": {"changes": {"autoApprove": true}},
             "vm": {"warm": {"defaultGuest": "linux"}},
             "projects": {"autoApprove": true}}
            """#)
        #expect(LegacyKeys.check(root) == [])
    }

    @Test func everyKeyInOneFileIsReported() throws {
        let root = try NodeBuilder.json(
            #"""
            {"schema": 1, "kind": "Global",
             "changes": {"autoApprove": true, "reviewTiming": "run-end"},
             "projects": {"a-1": {"autoApprove": true}, "b-2": {"autoApprove": false}},
             "vm": {"defaultGuest": "linux"}}
            """#)
        #expect(
            LegacyKeys.check(root).map(\.keyPath) == [
                "changes.autoApprove", "changes.reviewTiming", "projects.a-1.autoApprove",
                "projects.b-2.autoApprove", "vm.defaultGuest",
            ])
    }

    @Test func aCurrentFileHasNoRevisionOneKeys() throws {
        let examples = SchemaFileTests.repositoryRoot.appending(
            path: "tests/fixtures/config/examples")
        for name in ["global-config", "project-web-app-91c2e0"] {
            let text = try String(
                contentsOf: examples.appending(path: "\(name).json"), encoding: .utf8)
            #expect(LegacyKeys.check(try NodeBuilder.json(text)) == [], "\(name)")
        }
    }
}
