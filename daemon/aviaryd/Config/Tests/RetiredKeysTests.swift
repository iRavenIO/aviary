import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The keys of the removed advice, Auto and context-size features: a
/// file that still holds one loads, gives one notice for it, and the effective configuration
/// does not hold it.
@Suite struct RetiredKeysTests {
    typealias L = LoaderTests

    // MARK: Helpers (shared with the other config tests)

    /// A Project file for the web-app folder of `LoaderTests` with `body` after its header.
    static func projectText(_ body: String) -> String {
        """
        schema: 1
        kind: Project
        project:
          id: web-app-91c2e0
          name: web-app
          path: /Users/test/Projects/web-app
        \(body)
        """
    }

    /// A Global file with `body` after its header.
    static func globalText(_ body: String) -> String {
        """
        schema: 1
        kind: Global
        \(body)
        """
    }

    /// The snapshot of a Global file and a web-app Project file, each with its `body`.
    static func snapshot(global: String = "", project: String = "") -> ConfigSnapshot {
        L.load([L.globalPath: globalText(global), L.webAppPath: projectText(project)])
    }

    /// The schema findings under `prefix` of a Global file whose root holds `json` entries.
    static func globalSchema(_ json: String, prefix: String) throws -> [Diagnostic] {
        let document = try SchemaPassTests.json(#"{"schema": 1, "kind": "Global", "# + json + "}")
        return SchemaPass.check(document).filter { $0.keyPath.hasPrefix(prefix) }
    }

    static func runLevel(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json, file: "/test/run.flags")
    }

    // MARK: Tests

    static let globalBody = """
        run:
          context:
            size: "200000"
            warnAt: 60
            actAt: 80
            atAct: compact
        auto:
          context: suggest
          memory: off
          model: apply
          provider: local-model
        """

    @Test func theTableNamesTheEightKeys() {
        #expect(
            RunSettingKey.retiredKeys == [
                "run.context.size", "run.context.warnAt", "run.context.actAt",
                "run.context.atAct", "auto.context", "auto.memory", "auto.model",
                "auto.provider",
            ])
    }

    @Test func eachRetiredKeyLoadsAndGivesOneNotice() throws {
        let snapshot = Self.snapshot(global: Self.globalBody)
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(snapshot.global.notices.count == 8)
        for key in RunSettingKey.retiredKeys {
            #expect(snapshot.global.notices.contains("\(key) is no longer used and was ignored."))
        }
    }

    @Test func theEffectiveConfigurationHoldsNoRetiredKey() throws {
        let snapshot = Self.snapshot(
            global: Self.globalBody,
            project: "run:\n  context:\n    size: auto\nauto:\n  model: suggest\n")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(snapshot.projects.first { $0.projectID == "web-app-91c2e0" }?.notices.count == 2)
        let resolved = try L.resolve(snapshot, folder: L.webAppFolder)
        let config = resolved.config
        for key in RunSettingKey.retiredKeys {
            let path = try KeyPath(parsing: key)
            #expect(config.value(at: path) == nil, Comment(rawValue: key))
        }
        // The section holds only `sift`, which has a built-in default.
        #expect(config.value(at: KeyPath(keys: "run", "context", "sift"))?.string == "off")
        #expect(config.value(at: KeyPath(keys: "auto")) == nil)
    }

    @Test func anotherKeyBesideARetiredOneStillFails() {
        let snapshot = Self.snapshot(global: "run:\n  context:\n    size: auto\n    other: 1\n")
        #expect(!snapshot.isValid)
        #expect(snapshot.global.diagnostics.contains { $0.keyPath.hasPrefix("run.context") })
    }

    @Test func aFileWithoutRetiredKeysGivesNoNotice() {
        let snapshot = Self.snapshot(global: "run:\n  vm:\n    cpus: 4\n")
        #expect(snapshot.isValid)
        #expect(snapshot.global.notices.isEmpty)
    }
}
