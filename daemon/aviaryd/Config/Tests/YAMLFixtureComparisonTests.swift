import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Every YAML fixture under `tests/fixtures/config/`, read by the YAML pass on Yams and by
/// `MeaningFixtureYAML`, the small reader the meaning and schema tests were written with before
/// a real parser existed (plan task 26). The trees are compared ignoring marks, then the marks
/// of every value and key. Each difference is reported. A fixture is marked as a known issue
/// only where the old reader is the one that reads the file wrongly, and the reason says how.
@Suite struct YAMLFixtureComparisonTests {
    static let root = MeaningPassTests.repositoryRoot.appendingPathComponent(
        "tests/fixtures/config")

    /// Fixture paths relative to `tests/fixtures/config/`, sorted.
    static let fixtures: [String] = {
        let files =
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "yaml" }
            .map {
                String(
                    $0.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            }
            .sorted() ?? []
        return files
    }()

    /// Fixtures the old reader reads wrongly, and how. Each entry must still differ: a fixed
    /// reader makes the known issue fail as "not recorded".
    static let oldReaderIsWrong: [String: String] = [
        "yaml/core-schema.yaml":
            "the old reader knows only lowercase true, false, null, ~ and base-10 integers; it reads "
            + "True, FALSE, NULL, 0o755, 0x1F, 1e3, .5, -.inf and .nan as strings, which the "
            + "YAML 1.2 core schema reads as booleans, null, integers and numbers",
        "yaml/custom-tag.yaml":
            "the old reader has no tags: it reads `!deny allowlist` and `!!timestamp 2026-11-14` "
            + "as plain text, where spec 13.7 refuses custom tags",
        "yaml/integer-beyond-exact.yaml":
            "the old reader reads 9007199254740993 as an integer; the YAML pass refuses integers "
            + "beyond 2^53, which have no exact JSON number",
        "yaml/flow-and-block.yaml":
            "the old reader reads no flow collections other than [] and {}, and no block "
            + "scalars, so it refuses this valid file",
    ]

    /// Every difference between `mine` and `old`, as one line each.
    static func differences(_ mine: ConfigNode, _ old: ConfigNode) -> [String] {
        var out: [String] = []
        compare(mine, old, path: KeyPath(), keyMarks: nil, into: &out)
        return out
    }

    static func describe(_ node: ConfigNode) -> String {
        switch node.value {
        case .mapping(let entries): return "a mapping of \(entries.count) keys"
        case .sequence(let items): return "a sequence of \(items.count) items"
        default: return "\(node.value)"
        }
    }

    static func compare(
        _ mine: ConfigNode, _ old: ConfigNode, path: KeyPath,
        keyMarks: (SourceMark, SourceMark)?, into out: inout [String]
    ) {
        let name = path.isRoot ? "(root)" : path.description
        if let (a, b) = keyMarks, (a.line, a.column) != (b.line, b.column) {
            out.append(
                "\(name): key mark \(a.line):\(a.column) here, \(b.line):\(b.column) in the old reader"
            )
        }
        switch (mine.value, old.value) {
        case (.mapping(let a), .mapping(let b)):
            markDifference(mine, old, name, into: &out)
            if a.map(\.key) != b.map(\.key) {
                out.append("\(name): keys \(a.map(\.key)) here, \(b.map(\.key)) in the old reader")
            }
            for entry in a {
                guard let other = b.first(where: { $0.key == entry.key }) else { continue }
                compare(
                    entry.value, other.value, path: path.appending(key: entry.key),
                    keyMarks: (entry.keyMark, other.keyMark), into: &out)
            }
        case (.sequence(let a), .sequence(let b)):
            markDifference(mine, old, name, into: &out)
            if a.count != b.count {
                out.append("\(name): \(a.count) items here, \(b.count) in the old reader")
            }
            for (i, (x, y)) in zip(a, b).enumerated() {
                compare(x, y, path: path.appending(index: i), keyMarks: nil, into: &out)
            }
        default:
            if !mine.isEqualIgnoringMarks(to: old) {
                out.append("\(name): \(describe(mine)) here, \(describe(old)) in the old reader")
            } else {
                markDifference(mine, old, name, into: &out)
            }
        }
    }

    static func markDifference(
        _ mine: ConfigNode, _ old: ConfigNode, _ name: String, into out: inout [String]
    ) {
        let (a, b) = (mine.mark, old.mark)
        if (a.line, a.column) != (b.line, b.column) {
            out.append(
                "\(name): value mark \(a.line):\(a.column) here, \(b.line):\(b.column) in the old reader"
            )
        }
        if a.file != b.file {
            out.append("\(name): marks name \(a.file) here, \(b.file) in the old reader")
        }
    }

    /// The differences for one fixture, including one side refusing what the other reads.
    static func differences(forFixture name: String) throws -> [String] {
        let url = root.appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        let outcome = YAMLPass.run(data, fileURL: url)
        let old: Result<ConfigNode, any Error>
        if let text = String(data: data, encoding: .utf8) {
            var reader = MeaningFixtureYAML(text: text, file: url.path)
            old = Result { try reader.parse() }
        } else {
            old = .failure(MeaningFixtureYAML.Failure(description: "not UTF-8"))
        }
        switch (outcome, old) {
        case (.document(let document), .success(let oldRoot)):
            return differences(document.root, oldRoot)
        case (.document, .failure(let error)):
            return ["the YAML pass reads the file; the old reader refuses it: \(error)"]
        case (.invalid(let diagnostics), .success):
            return [
                "the YAML pass refuses the file; the old reader reads it: "
                    + diagnostics.map { $0.render(homeDirectory: "/nowhere") }.joined(
                        separator: "; ")
            ]
        case (.invalid, .failure):
            return []
        }
    }

    @Test func fixturesAreFound() {
        #expect(Self.fixtures.contains("meaning/many-errors.yaml"))
        #expect(Self.fixtures.contains("schema/valid-global.yaml"))
        #expect(Self.fixtures.contains("yaml/marks.yaml"))
        #expect(Set(Self.oldReaderIsWrong.keys).isSubset(of: Set(Self.fixtures)))
    }

    @Test(arguments: fixtures) func sameTreeAndMarks(_ name: String) throws {
        let found = try Self.differences(forFixture: name)
        if let reason = Self.oldReaderIsWrong[name] {
            withKnownIssue(Comment(rawValue: reason)) {
                for difference in found {
                    Issue.record(Comment(rawValue: "\(name): \(difference)"))
                }
            }
        } else {
            for difference in found {
                Issue.record(Comment(rawValue: "\(name): \(difference)"))
            }
        }
    }
}
