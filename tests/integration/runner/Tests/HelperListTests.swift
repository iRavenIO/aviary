import Foundation
import Testing

@testable import aviary_integration

// The integration setup copies the same gateway helpers to `Contents/Helpers` as the app bundle
// does, so the daemon finds each one in both. A helper that the setup leaves out goes unnoticed:
// without av-registry the container image cache is only off.

@Suite struct HelperListTests {
    /// The repository root, from this file's place: tests/integration/runner/Tests.
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The helper names of the `for h in ...; do` loop in project.yml that copies them to
    /// `Contents/Helpers`.
    private static func bundledHelpers() throws -> [String] {
        let text = try String(
            contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let line = try #require(
            text.split(separator: "\n").first {
                $0.contains("for h in ") && $0.contains("av-netstack")
            })
        let after = try #require(line.range(of: "for h in ")).upperBound
        let list = line[after...].prefix { $0 != ";" }
        return list.split(separator: " ").map(String.init)
    }

    @Test func setupCopiesEveryBundledHelper() throws {
        #expect(Set(HostSession.goHelpers) == Set(try Self.bundledHelpers()))
    }

    @Test func registryHelperIsCopied() {
        #expect(HostSession.goHelpers.contains("av-registry"))
    }

    /// Each helper is built by `make build-go` to `.build/go`: it has a command folder.
    @Test func everyHelperHasACommand() {
        for name in HostSession.goHelpers {
            let module =
                ["av-diff": "helpers/av-diff", "av-remote": "go/client"][name] ?? "gateway"
            let folder = Self.root.appendingPathComponent("\(module)/cmd/\(name)").path
            #expect(FileManager.default.fileExists(atPath: folder), "\(folder)")
        }
    }

    /// The hosted scenarios' `Contents/Resources` takes these from where the bundle does.
    @Test func theResourcesComeFromWhereTheBundleTakesThem() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let project = try String(
            contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        for resource in HostSession.appResources {
            #expect(project.contains(resource.source))
            #expect(
                FileManager.default.fileExists(
                    atPath: root.appendingPathComponent(resource.source).path))
        }
    }
}

/// The stand-in model of `run-task` stays outside the product.
@Suite struct StandInHelperTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The word in any spelling, but not the start of "standing".
    private static func namesStandIn(_ text: String) -> Bool {
        text.range(
            of: "stand[-_]?in(?![a-z])", options: [.regularExpression, .caseInsensitive]) != nil
    }

    @Test func theSearchFindsEverySpelling() {
        for text in ["av-injector-standin", "-tags aviary_standin", "a stand-in", "StandIn"] {
            #expect(Self.namesStandIn(text), "\(text)")
        }
        #expect(!Self.namesStandIn("a standing go-ahead"))
    }

    /// The bundle's project, every script, the packaging folder, and every Makefile rule except
    /// `integration-build`, which builds the stand-in for the runner.
    @Test func noBundleOrReleaseStepNamesTheStandIn() throws {
        let fm = FileManager.default
        var files = ["project.yml"]
        for folder in ["scripts", "packaging"] {
            let path = Self.root.appendingPathComponent(folder).path
            files += try fm.subpathsOfDirectory(atPath: path).map { "\(folder)/\($0)" }
        }
        #expect(files.contains("scripts/release.sh"))
        // The two lines that may: the check that refuses to pack the stand-in, and the name lint,
        // which lets the stand-in's own source name a provider.
        let allowed = [
            "scripts/check-injector.sh": "test_only='gateway/internal/standin'",
            "scripts/check-agent-names.py":
                #"    r"^gateway/internal/standin/",              # the stand-in model server, only built for tests"#,
        ]
        for file in files {
            guard let data = fm.contents(atPath: Self.root.appendingPathComponent(file).path)
            else { continue }
            var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            if let line = allowed[file] {
                let index = try #require(lines.firstIndex(of: line))
                lines.remove(at: index)
            }
            #expect(!lines.contains(where: Self.namesStandIn), "\(file)")
        }
        // Both ways to pack the app run that check.
        for script in ["scripts/make-package.sh", "scripts/make-dmg.sh"] {
            let text = try String(
                contentsOf: Self.root.appendingPathComponent(script), encoding: .utf8)
            #expect(
                text.contains(
                    "check-injector.sh\(script.hasSuffix("dmg.sh") ? "\"" : "") "
                        + "\"$built/Contents/Helpers/av-injector\" || fail"),
                "\(script)")
        }

        let makefile = try String(
            contentsOf: Self.root.appendingPathComponent("Makefile"), encoding: .utf8)
        var rule = ""
        var builders: Set<String> = []
        var callers: Set<String> = []
        for line in makefile.split(separator: "\n") where !line.hasPrefix("#") {
            if !line.hasPrefix("\t") { rule = String(line.prefix { $0 != ":" }) }
            if Self.namesStandIn(String(line)) { builders.insert(rule) }
            if line.contains("integration-build") { callers.insert(rule) }
        }
        #expect(builders == ["integration-build"])
        // What reaches that rule runs or checks scenarios; nothing that makes the product does.
        let tests = callers.subtracting(["integration-build", ".PHONY"])
        #expect(
            tests.allSatisfy { $0.hasSuffix("-integration") || $0.hasSuffix("-gate") },
            "\(tests.sorted())")
        #expect(!HostSession.goHelpers.contains { Self.namesStandIn($0) })
    }

    @Test func theFakeKeyIsTheOneTheStandInAccepts() throws {
        let text = try String(
            contentsOf: Self.root.appendingPathComponent("gateway/internal/standin/handler.go"),
            encoding: .utf8)
        #expect(text.contains("const Key = \"\(RunTaskScenario.key)\""))
        #expect(text.contains("const Answer = \"\(RunTaskScenario.answer)\""))
        #expect(text.contains("AskedHost   = \"\(RunTaskScenario.asked)\""))
        #expect(text.contains("VisitedHost = \"\(RunTaskScenario.visited)\""))
    }
}
