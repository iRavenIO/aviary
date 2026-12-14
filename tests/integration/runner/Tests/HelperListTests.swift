import Foundation
import Testing

@testable import aviary_integration

// The integration setup copies the same gateway helpers to `Contents/Helpers` as the app bundle
// does, so the daemon finds each one in both (finding 1 of the first k-containers run: the
// setup left av-registry out and the container image cache was off).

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
            let module = name == "av-diff" ? "helpers/av-diff" : "gateway"
            let folder = Self.root.appendingPathComponent("\(module)/cmd/\(name)").path
            #expect(FileManager.default.fileExists(atPath: folder), "\(folder)")
        }
    }
}
