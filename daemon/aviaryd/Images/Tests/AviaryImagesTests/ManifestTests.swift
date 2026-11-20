import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// The image manifest of spec 8.6 (plan task 3), written as canonical `manifest.json`.
@Suite struct ManifestTests {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let fixtures = repositoryRoot.appendingPathComponent("tests/fixtures/images/manifest")

    static func hex(_ character: Character) -> String { String(repeating: character, count: 64) }

    /// A project image manifest with every field set. Lists are given out of order.
    static func project() -> ImageManifest {
        ImageManifest(
            id: "img_01JD8X3Q4R5S6T7V8W9XAYBZC0", version: 3, digest: hex("d"),
            imageKey: hex("e"),
            base: ImageManifest.BaseReference(
                id: "base_01JD8X0000000000000000000A", version: 1, digest: hex("a")),
            configSchema: 1, configHash: hex("c"), builtAt: 1_794_000_000_000_000,
            buildId: "build_01JD8X3Q4R5S6T7V8W9XAYBZC1", durationMs: 182_345,
            guestVersion: "0.1.0+0123456789ab", agentVersion: "2.0.14",
            packages: ImageManifest.Packages(
                installed: [
                    ImageManifest.Package(
                        name: "git", version: "1:2.43.0-1ubuntu7", architecture: "arm64"),
                    ImageManifest.Package(
                        name: "curl", version: "8.5.0-2ubuntu10", architecture: "arm64"),
                ]),
            setuid: [
                ImageManifest.SetuidFile(
                    path: "/usr/bin/sudo", mode: "4755", setuid: true, setgid: false),
                ImageManifest.SetuidFile(
                    path: "/usr/bin/chage", mode: "2755", setuid: false, setgid: true),
            ],
            log: hex("f"))
    }

    /// A base image manifest: no base, no schema, no hash.
    static func baseImage() -> ImageManifest {
        ImageManifest(
            id: "base_01JD8X0000000000000000000A", version: 1, digest: hex("a"),
            imageKey: hex("b"), base: nil, configSchema: nil, configHash: nil,
            builtAt: 1_793_000_000_000_000, buildId: "build_01JD8W0000000000000000000B",
            durationMs: 412_000, guestVersion: "0.1.0+0123456789ab", agentVersion: "2.0.14",
            packages: ImageManifest.Packages(installed: [
                ImageManifest.Package(name: "nodejs", version: "22.11.0", architecture: "arm64")
            ]),
            setuid: [], log: hex("9"))
    }

    static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func everyFieldOfTheSpecIsWritten() throws {
        guard case .object(let members) = try Self.project().jsonValue() else {
            Issue.record("the manifest is not an object")
            return
        }
        // Spec 8.6, field by field.
        #expect(
            Set(members.keys) == [
                "id", "version", "digest", "imageKey", "base", "configSchema", "configHash",
                "builtAt", "buildId", "durationMs", "guestVersion", "agentVersion", "packages",
                "setuid", "log",
            ])
        guard case .object(let base) = members["base"] else {
            Issue.record("base is not an object")
            return
        }
        #expect(Set(base.keys) == ["id", "version", "digest"])
        guard case .object(let packages) = members["packages"] else {
            Issue.record("packages is not an object")
            return
        }
        #expect(Set(packages.keys) == ["installed", "runtimes"])
    }

    @Test func theFileIsCanonicalAndMatchesTheFixtures() throws {
        for (manifest, name) in [(Self.project(), "project.json"), (Self.baseImage(), "base.json")]
        {
            let bytes = try manifest.canonicalJSON()
            let expected = try Data(contentsOf: Self.fixtures.appendingPathComponent(name))
            #expect(
                String(decoding: bytes, as: UTF8.self)
                    == String(decoding: expected, as: UTF8.self)
                    .trimmingCharacters(in: .newlines), "\(name)")
            #expect(try CanonicalJSON.encode(manifest.jsonValue()) == bytes)
        }
    }

    @Test func listsAreSortedSoTheBytesAreStable() throws {
        let manifest = Self.project()
        #expect(manifest.packages.installed.map(\.name) == ["curl", "git"])
        #expect(manifest.setuid.map(\.path) == ["/usr/bin/chage", "/usr/bin/sudo"])
        var reversed = manifest
        reversed.packages.installed.reverse()
        reversed.setuid.reverse()
        let decoded = try ImageManifest.decode(try CanonicalJSON.encode(reversed.jsonValue()))
        #expect(decoded == manifest)
    }

    @Test func aManifestReadsBackEqual() throws {
        for manifest in [Self.project(), Self.baseImage()] {
            #expect(try ImageManifest.decode(manifest.canonicalJSON()) == manifest)
        }
    }

    @Test func writeAndReadInAFolder() throws {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try Self.project().write(toFolder: folder)
        #expect(url.lastPathComponent == "manifest.json")
        #expect(try Data(contentsOf: url) == Self.project().canonicalJSON())
        #expect(try ImageManifest.read(fromFolder: folder) == Self.project())
        let missing = folder.appendingPathComponent("none")
        #expect(throws: AviaryError.self) { try ImageManifest.read(fromFolder: missing) }
    }

    /// `text` is the project manifest's canonical text with `old` replaced by `new`.
    static func edited(_ old: String, _ new: String) throws -> Data {
        let text = String(decoding: try project().canonicalJSON(), as: UTF8.self)
        #expect(text.contains(old), "\(old)")
        return Data(text.replacingOccurrences(of: old, with: new).utf8)
    }

    @Test func unknownFieldsNullsAndWrongTypesAreRefused() throws {
        let cases: [(String, String)] = [
            (#""version":3"#, #""version":3,"extra":1"#),
            (#""configSchema":1"#, #""configSchema":null"#),
            (#""version":3"#, #""version":"3""#),
            (#""setuid":true"#, #""setuid":1"#),
            (#""version":3"#, #""version":3.5"#),
            (#""runtimes":{}"#, #""runtimes":{},"other":[]"#),
            (
                #""architecture":"arm64","name":"curl""#,
                #""architecture":"arm64","name":"curl","x":1"#
            ),
        ]
        for (old, new) in cases {
            let data = try Self.edited(old, new)
            #expect(throws: AviaryError.self, "\(new)") { try ImageManifest.decode(data) }
        }
        #expect(throws: AviaryError.self) { try ImageManifest.decode(Data("[]".utf8)) }
        #expect(throws: AviaryError.self) { try ImageManifest.decode(Data("{".utf8)) }
    }

    @Test func fieldsThatBreakTheRulesAreRefused() {
        let edits: [(String, (inout ImageManifest) -> Void)] = [
            ("id", { $0.id = "img_nope" }),
            ("id prefix", { $0.id = "run_01JD8X3Q4R5S6T7V8W9XAYBZC0" }),
            ("version", { $0.version = 0 }),
            ("digest", { $0.digest = "abc" }),
            ("imageKey", { $0.imageKey = Self.hex("E") }),
            ("base missing", { $0.base = nil }),
            ("base id", { $0.base?.id = "img_01JD8X3Q4R5S6T7V8W9XAYBZC0" }),
            ("base version", { $0.base?.version = 0 }),
            ("base digest", { $0.base?.digest = "" }),
            ("configSchema missing", { $0.configSchema = nil }),
            ("configSchema", { $0.configSchema = 0 }),
            ("configHash missing", { $0.configHash = nil }),
            ("configHash", { $0.configHash = "x" }),
            ("builtAt", { $0.builtAt = -1 }),
            ("buildId", { $0.buildId = "01JD8X3Q4R5S6T7V8W9XAYBZC1" }),
            ("buildId ulid", { $0.buildId = "build_x" }),
            ("durationMs", { $0.durationMs = -1 }),
            ("guestVersion", { $0.guestVersion = "" }),
            ("agentVersion", { $0.agentVersion = "" }),
            (
                "package",
                {
                    $0.packages.installed.append(
                        ImageManifest.Package(name: "", version: "1", architecture: "arm64"))
                }
            ),
            ("setuid path", { $0.setuid[0].path = "usr/bin/x" }),
            ("setuid mode", { $0.setuid[0].mode = "755" }),
            ("setuid mode digits", { $0.setuid[0].mode = "4789" }),
            (
                "setuid bits",
                {
                    $0.setuid[0].setuid = false
                    $0.setuid[0].setgid = false
                }
            ),
            ("log", { $0.log = "blob" }),
        ]
        #expect(throws: Never.self) { try Self.project().validate() }
        for (name, edit) in edits {
            var manifest = Self.project()
            edit(&manifest)
            #expect(throws: AviaryError.self, "\(name)") { try manifest.validate() }
            #expect(throws: AviaryError.self, "\(name)") { try manifest.canonicalJSON() }
        }
    }

    @Test func aBaseImageNeedsNoBaseSchemaOrHash() throws {
        let manifest = Self.baseImage()
        #expect(manifest.isBaseImage)
        try manifest.validate()
        guard case .object(let members) = try manifest.jsonValue() else {
            Issue.record("the manifest is not an object")
            return
        }
        #expect(members["base"] == nil)
        #expect(members["configSchema"] == nil)
        #expect(members["configHash"] == nil)
        var wrong = manifest
        wrong.id = "base_bad"
        #expect(throws: AviaryError.self) { try wrong.validate() }
    }
}
