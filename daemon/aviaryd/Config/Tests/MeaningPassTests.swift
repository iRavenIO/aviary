import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Pass 3 of spec 13.7 (plan task 11, test CF-4 at unit level). One YAML fixture per rule in
/// `tests/fixtures/config/meaning/`; each fixture ends with `# expect:` lines naming the
/// position, key path and related line of every error it must produce, or `# expect: none`.
@Suite struct MeaningPassTests {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let fixtureFolder = repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/meaning")

    static let fixtures = [
        "allow-private", "allow-private-unreadable", "baseimage", "contradiction-agent-block",
        "contradiction-apply-direct",
        "contradiction-apply-profile", "contradiction-network-mode",
        "contradiction-network-profile", "image-base-os-default", "image-base-os-mismatch",
        "image-base-unknown", "image-files-in-project", "image-sha256", "many-errors",
        "path-ancestor-of-data", "path-home-folder", "path-inside-data", "path-missing",
        "path-not-folder", "path-pattern-invalid", "rule-id-duplicate", "user-unknown",
        "valid-project",
    ]

    /// A file system with a few folders and one file below a fake home folder.
    struct FakeFileSystem: MeaningFileSystem {
        let directories: Set<String>
        let files: Set<String>

        func itemKind(atPath path: String) -> FileItemKind {
            if directories.contains(path) { return .directory }
            if files.contains(path) { return .other }
            return .missing
        }
    }

    static let home = "/Users/test"

    static func context() -> MeaningContext {
        MeaningContext(
            homeDirectory: home,
            projectPaths: ["/Users/test/Projects/api"],
            baseDefinitions: [
                BaseDefinition(name: "ubuntu-24.04", os: "linux"),
                BaseDefinition(name: "macos-15", os: "macos"),
                BaseDefinition(name: "company-base", os: "linux", users: ["deploy"]),
            ],
            fileSystem: FakeFileSystem(
                directories: [
                    "/", "/Users", home, "/Users/test/Projects", "/Users/test/Projects/web-app",
                    "/Users/test/Projects/api", "/Users/test/.aviary",
                    "/Users/test/.aviary/projects",
                ],
                files: ["/Users/test/Projects/notes.txt"]))
    }

    /// One expected error: `line:column keyPath [related N]`.
    struct Expected: Hashable, CustomStringConvertible {
        let line: Int
        let column: Int
        let keyPath: String
        let related: Int?

        var description: String {
            "\(line):\(column) \(keyPath)" + (related.map { " related \($0)" } ?? "")
        }
    }

    static func expectations(in text: String) throws -> Set<Expected> {
        var out: Set<Expected> = []
        var sawNone = false
        for line in text.split(separator: "\n") where line.hasPrefix("# expect: ") {
            let words = line.dropFirst("# expect: ".count).split(separator: " ").map(String.init)
            if words == ["none"] {
                sawNone = true
                continue
            }
            let position = words[0].split(separator: ":").compactMap { Int($0) }
            try #require(position.count == 2 && (words.count == 2 || words.count == 4))
            let related = words.count == 4 ? Int(words[3]) : nil
            out.insert(
                Expected(
                    line: position[0], column: position[1], keyPath: words[1], related: related))
        }
        try #require(sawNone != !out.isEmpty, "a fixture needs expect lines or expect: none")
        return out
    }

    static func load(_ name: String) throws -> (ConfigDocument, String) {
        let url = fixtureFolder.appendingPathComponent(name + ".yaml")
        let data = try Data(contentsOf: url)
        let text = try #require(String(data: data, encoding: .utf8))
        var reader = MeaningFixtureYAML(text: text, file: url.path)
        let root = try reader.parse()
        return (ConfigDocument(fileURL: url, root: root, rawText: data), text)
    }

    @Test func everyFixtureIsListed() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.fixtureFolder.path)
            .filter { $0.hasSuffix(".yaml") }.map { String($0.dropLast(5)) }
        #expect(Set(names) == Set(Self.fixtures))
    }

    @Test(arguments: fixtures) func fixture(_ name: String) throws {
        let (document, text) = try Self.load(name)
        let expected = try Self.expectations(in: text)
        let diagnostics = MeaningPass.check(document, context: Self.context())
        let got = Set(
            diagnostics.map {
                Expected(
                    line: $0.line, column: $0.column, keyPath: $0.keyPath, related: $0.relatedLine)
            })
        #expect(got == expected, "\(name): \(diagnostics.map { $0.render() })")
        #expect(diagnostics.count == got.count, "\(name): duplicate findings")
        for diagnostic in diagnostics {
            #expect(diagnostic.filePath == document.fileURL.path)
            #expect(diagnostic.severity == .error)
            #expect(!diagnostic.problem.isEmpty && !diagnostic.keyPath.isEmpty)
            #expect(!(diagnostic.hint ?? "").isEmpty, "\(name): \(diagnostic.render())")
        }
    }

    /// The text of the 13.7 example, with Aviary names.
    @Test func specExampleRendersAsWritten() throws {
        let (document, _) = try Self.load("contradiction-apply-direct")
        let diagnostics = MeaningPass.check(document, context: Self.context())
        try #require(diagnostics.count == 1)
        let rendered = diagnostics[0].render(homeDirectory: "/nowhere")
        #expect(
            rendered == document.fileURL.path + ":9:5: error: run.changes.apply has no effect "
                + "with run.filesystem.mode: direct (line 6)\n"
                + "  hint: remove run.changes, or use filesystem mode isolated")
    }

    @Test func validateThrowsEveryFinding() throws {
        let (document, _) = try Self.load("many-errors")
        do {
            try MeaningPass.validate(document, context: Self.context())
            Issue.record("validate did not throw")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.diagnostics.count == 7)
            #expect(error.diagnostics.map(\.line) == error.diagnostics.map(\.line).sorted())
        }
        let (valid, _) = try Self.load("valid-project")
        try MeaningPass.validate(valid, context: Self.context())
    }

    @Test func checkedMessages() throws {
        let (document, _) = try Self.load("image-base-os-mismatch")
        let found = MeaningPass.check(document, context: Self.context())
        #expect(
            found.map { $0.render(homeDirectory: "/nowhere") }.first?.hasSuffix(
                "image.base: \"company-base\" is a linux base, but image.os is macos (line 8)\n"
                    + "  hint: set image.os to linux, or use a macos base: macos-15") == true)
        let (paths, _) = try Self.load("path-home-folder")
        #expect(
            MeaningPass.check(paths, context: Self.context()).first?.problem
                == "\"/Users/test/Projects/..\" is the home folder, which a project can't share")
    }

    @Test func lexicalShareBoundary() {
        let boundary = LexicalShareBoundary(homeDirectory: "/Users/test/")
        #expect(boundary.refusal(forRoot: "/")?.problem == "is the root folder")
        #expect(boundary.refusal(forRoot: "/Users/test")?.problem == "is the home folder")
        #expect(boundary.refusal(forRoot: "/Users")?.problem == "contains ~/.aviary")
        #expect(boundary.refusal(forRoot: "/Users/test/.aviary")?.problem == "is inside ~/.aviary")
        #expect(
            boundary.refusal(forRoot: "/Users/test/.aviary/projects/x")?.problem
                == "is inside ~/.aviary")
        #expect(boundary.refusal(forRoot: "/Users/test/Projects/web-app") == nil)
        #expect(boundary.refusal(forRoot: "/Users/test2") == nil)
        #expect(boundary.refusal(forRoot: "/Users/test/.aviary2") == nil)
        let moved = LexicalShareBoundary(homeDirectory: "/Users/test", dataDirectory: "/data/av")
        #expect(moved.refusal(forRoot: "/data")?.problem == "contains ~/.aviary")
        // Spec 9.13: the home folder "or any ancestor of it".
        #expect(moved.refusal(forRoot: "/Users")?.problem == "contains the home folder")
    }

    /// The fixed folders of spec 9.13, `storage.root` both ways, and case on a volume that
    /// ignores it (review finding M3).
    @Test func lexicalShareBoundaryFollows9_13() {
        let plain = LexicalShareBoundary(homeDirectory: "/Users/test")
        for system in [
            "/System", "/System/Library", "/Library/Caches", "/Applications", "/usr/local/src",
            "/bin", "/sbin", "/private/var/folders/x",
        ] {
            #expect(
                plain.refusal(forRoot: system)?.problem.hasPrefix("is in the system folder /")
                    == true, "\(system)")
        }
        #expect(plain.refusal(forRoot: "/Volumes")?.problem == "is the folder of mounted volumes")
        #expect(plain.refusal(forRoot: "/Volumes/Data")?.problem == "is the root of a volume")
        #expect(plain.refusal(forRoot: "/Volumes/Data/Projects/web") == nil)
        #expect(plain.refusal(forRoot: "/usrx") == nil)

        // The built-in storage.root, ~/Library/Application Support/Aviary.
        let data = "/Users/test/Library/Application Support/Aviary"
        #expect(plain.refusal(forRoot: data)?.problem == "is inside the data folder (storage.root)")
        #expect(
            plain.refusal(forRoot: data + "/runs")?.problem
                == "is inside the data folder (storage.root)")
        #expect(
            plain.refusal(forRoot: "/Users/test/Library")?.problem
                == "contains the data folder (storage.root)")
        #expect(plain.refusal(forRoot: "/Users/test/Library/Other") == nil)
        let moved = LexicalShareBoundary(homeDirectory: "/Users/test", storageRoot: "/srv/aviary")
        #expect(
            moved.refusal(forRoot: "/srv")?.problem == "contains the data folder (storage.root)")
        #expect(moved.refusal(forRoot: data) == nil)

        // Case: only on a volume that ignores it.
        let folded = LexicalShareBoundary(homeDirectory: "/Users/test", ignoresCase: true)
        #expect(folded.refusal(forRoot: "/users/TEST")?.problem == "is the home folder")
        #expect(
            folded.refusal(forRoot: "/Users/test/.AVIARY/projects")?.problem
                == "is inside ~/.aviary")
        #expect(folded.refusal(forRoot: "/USR/local")?.problem == "is in the system folder /usr")
        #expect(plain.refusal(forRoot: "/USR/local") == nil)
        #expect(
            folded.refusal(forRoot: "/users/test/library/application support/aviary")?.problem
                == "is inside the data folder (storage.root)")
        #expect(plain.refusal(forRoot: "/users/TEST") == nil)
    }

    @Test func pathNormalization() {
        let n = { MeaningPaths.normalize($0, homeDirectory: "/Users/test") }
        #expect(n("~") == "/Users/test")
        #expect(n("~/a/./b/../c/") == "/Users/test/a/c")
        #expect(n("//a//b") == "/a/b")
        #expect(n("/..") == "/")
        #expect(n("relative/x") == nil)
        #expect(n("~other/x") == nil)
        #expect(MeaningPaths.isInside("/a/b", folder: "/a"))
        #expect(!MeaningPaths.isInside("/ab", folder: "/a"))
        #expect(MeaningPaths.isInside("/x", folder: "/"))
    }

    @Test(
        arguments: [
            ("/", nil), ("/**", nil), ("/*/*/info/refs", nil), ("/v1/messages", nil),
            ("/api/", nil), ("/*/*/releases/download/**", nil),
            ("v1", "it must start with /"), ("/v1*", "* must be a whole segment"),
            ("/**/x", "** may only end the pattern"), ("/a//b", "it has an empty segment (//)"),
            ("/a b", "it contains white space"), ("/a/***", "* must be a whole segment"),
        ] as [(String, String?)])
    func pathPatternGrammar(_ pattern: String, _ problem: String?) {
        #expect(NetworkChecks.pathPatternProblem(pattern) == problem)
    }

    @Test func rangeContainment() throws {
        func r(_ s: String) throws -> MeaningCIDR { try #require(MeaningCIDR(parsing: s)) }
        #expect(try r("10.1.2.0/24").isInside(r("10.0.0.0/8")))
        #expect(try r("10.0.0.0/8").isInside(r("10.0.0.0/8")))
        #expect(try !r("10.0.0.0/7").isInside(r("10.0.0.0/8")))
        #expect(try r("172.31.255.0/24").isInside(r("172.16.0.0/12")))
        #expect(try !r("172.32.0.0/16").isInside(r("172.16.0.0/12")))
        #expect(try r("100.127.0.0/16").isInside(r("100.64.0.0/10")))
        #expect(try !r("100.128.0.0/16").isInside(r("100.64.0.0/10")))
        #expect(try r("fdff::/16").isInside(r("fc00::/7")))
        #expect(try !r("fe00::/7").isInside(r("fc00::/7")))
        #expect(try !r("::ffff:10.0.0.0/104").isInside(r("10.0.0.0/8")))
        #expect(MeaningCIDR(parsing: "10.0.0.0/33") == nil)
        #expect(MeaningCIDR(parsing: "10.0.0.0") == nil)
        #expect(MeaningCIDR(parsing: "10.0.0.0/+8") == nil)
        #expect(MeaningCIDR(parsing: "fc00::/129") == nil)
    }

    /// A value the range reader can't read is reported with a fix, not skipped (finding H2).
    @Test func anUnreadableRangeIsReported() throws {
        typealias B = NodeBuilder
        let root = try B.json(
            #"""
            {"schema": 1, "kind": "Global",
             "run": {"network": {"allowPrivate": ["0.0.0.0/0\n", "10.0.0.0/8"]}}}
            """#)
        let document = ConfigDocument(
            fileURL: URL(fileURLWithPath: B.defaultFile), root: root, rawText: Data())
        let found = MeaningPass.check(document, context: Self.context())
        #expect(found.map(\.keyPath) == ["run.network.allowPrivate[0]"])
        #expect(found.first?.problem == #""0.0.0.0/0\n" is not an address range"#)
        #expect(found.first?.hint?.hasPrefix("write an IPv4 or IPv6 range") == true)
    }

    @Test func sha256Shape() {
        #expect(ImageChecks.isSHA256(String(repeating: "aF0", count: 21) + "e"))
        #expect(!ImageChecks.isSHA256(String(repeating: "a", count: 63)))
        #expect(!ImageChecks.isSHA256(String(repeating: "a", count: 65)))
        #expect(!ImageChecks.isSHA256(String(repeating: "g", count: 64)))
    }

    /// Only a Project file has a `project.path` to check; a run block in another kind is still
    /// checked for contradictions, and a missing kind checks hashes only.
    @Test func kindsDecideWhatIsChecked() throws {
        typealias B = NodeBuilder
        let root = B.mapping([
            B.entry("kind", B.string("Global", at: B.mark(1, 7))),
            B.entry(
                "project",
                B.mapping([
                    B.entry("path", B.string("/nowhere", at: B.mark(3, 9)), keyAt: B.mark(3, 3))
                ])),
        ])
        let document = ConfigDocument(
            fileURL: URL(fileURLWithPath: "/test/config.yaml"), root: root, rawText: Data())
        #expect(MeaningPass.check(document, context: Self.context()).isEmpty)
    }

    @Test func localFileSystem() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("meaning-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("f.txt")
        try Data("x".utf8).write(to: file)
        let fs = LocalMeaningFileSystem()
        #expect(fs.itemKind(atPath: folder.path) == .directory)
        #expect(fs.itemKind(atPath: file.path) == .other)
        #expect(fs.itemKind(atPath: folder.appendingPathComponent("none").path) == .missing)
    }
}

/// A reader for the small block-style YAML subset the meaning fixtures use, so they carry real
/// lines and columns before the YAML pass on Yams exists (plan task 26): block mappings, block
/// sequences (with `- key: value` items), plain and quoted scalars, `[]`, and `#` comments.
/// Plain scalars become integers, booleans or null as the YAML 1.2 core schema reads them.
struct MeaningFixtureYAML {
    struct Line {
        let number: Int
        var indent: Int
        var content: String
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    var lines: [Line] = []
    var index = 0
    let file: String

    init(text: String, file: String) {
        self.file = file
        for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let stripped = Self.stripComment(String(raw))
            let trimmed = stripped.drop { $0 == " " }
            guard !trimmed.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let indent = stripped.count - trimmed.count
            lines.append(
                Line(
                    number: i + 1, indent: indent,
                    content: String(trimmed).trimmingCharacters(in: .whitespaces)))
        }
    }

    static func stripComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for (offset, c) in line.enumerated() {
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "#" && previous == " " {
                return String(line.prefix(offset))
            }
            previous = c
        }
        return line
    }

    mutating func parse() throws -> ConfigNode {
        guard !lines.isEmpty else { return ConfigNode(.null, mark: mark(1, 1)) }
        let node = try block(indent: lines[0].indent)
        guard index == lines.count else {
            throw Failure(description: "unexpected text at line \(lines[index].number)")
        }
        return node
    }

    func mark(_ line: Int, _ column: Int) -> SourceMark {
        SourceMark(file: file, line: line, column: column)
    }

    static func isItem(_ content: String) -> Bool { content == "-" || content.hasPrefix("- ") }

    /// The key and the rest of a `key: value` or `key:` line, or `nil` when it is no such line.
    static func splitKey(_ content: String) -> (key: String, rest: String, restOffset: Int)? {
        guard let first = content.first, first != "\"", first != "'" else { return nil }
        if let range = content.range(of: ": ") {
            let key = String(content[..<range.lowerBound])
            let restStart = content[range.upperBound...].prefix { $0 == " " }.count
            let offset =
                content.distance(from: content.startIndex, to: range.upperBound)
                + restStart
            return (key, String(content.dropFirst(offset)), offset)
        }
        if content.hasSuffix(":") { return (String(content.dropLast()), "", content.count) }
        return nil
    }

    mutating func block(indent: Int) throws -> ConfigNode {
        Self.isItem(lines[index].content)
            ? try sequence(indent: indent) : try mapping(indent: indent)
    }

    mutating func mapping(indent: Int) throws -> ConfigNode {
        var entries: [ConfigNode.Entry] = []
        while index < lines.count, lines[index].indent == indent, !Self.isItem(lines[index].content)
        {
            let line = lines[index]
            guard let (key, rest, offset) = Self.splitKey(line.content) else {
                throw Failure(description: "expected `key:` at line \(line.number)")
            }
            let keyMark = mark(line.number, indent + 1)
            index += 1
            let value: ConfigNode
            if !rest.isEmpty {
                value = scalar(rest, line: line.number, column: indent + 1 + offset)
            } else if index < lines.count,
                lines[index].indent > indent
                    || (lines[index].indent == indent && Self.isItem(lines[index].content))
            {
                value = try block(indent: lines[index].indent)
            } else {
                value = ConfigNode(.null, mark: mark(line.number, indent + 1 + line.content.count))
            }
            entries.append(ConfigNode.Entry(key: key, keyMark: keyMark, value: value))
        }
        return ConfigNode(.mapping(entries), mark: entries.first?.keyMark ?? mark(1, 1))
    }

    mutating func sequence(indent: Int) throws -> ConfigNode {
        var items: [ConfigNode] = []
        while index < lines.count, lines[index].indent == indent, Self.isItem(lines[index].content)
        {
            let line = lines[index]
            let rest = String(line.content.dropFirst(2))
            if rest.isEmpty {
                index += 1
                items.append(try block(indent: lines[index].indent))
            } else if Self.splitKey(rest) != nil {
                // `- key: value` opens a mapping whose keys sit two columns further in.
                lines[index].indent = indent + 2
                lines[index].content = rest
                items.append(try mapping(indent: indent + 2))
            } else {
                index += 1
                items.append(scalar(rest, line: line.number, column: indent + 3))
            }
        }
        return ConfigNode(.sequence(items), mark: items.first?.mark ?? mark(1, 1))
    }

    func scalar(_ text: String, line: Int, column: Int) -> ConfigNode {
        let m = mark(line, column)
        if text.count >= 2, let q = text.first, q == "\"" || q == "'", text.last == q {
            return ConfigNode(.string(String(text.dropFirst().dropLast())), mark: m)
        }
        switch text {
        case "[]": return ConfigNode(.sequence([]), mark: m)
        case "{}": return ConfigNode(.mapping([]), mark: m)
        case "true": return ConfigNode(.bool(true), mark: m)
        case "false": return ConfigNode(.bool(false), mark: m)
        case "null", "~": return ConfigNode(.null, mark: m)
        default: break
        }
        if let i = Int(text) { return ConfigNode(.int(i), mark: m) }
        return ConfigNode(.string(text), mark: m)
    }
}
