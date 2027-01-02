import AviaryKit
import AviaryTestSupport
import Foundation
import Testing

@testable import aviary

/// The unified diff of `run --task --output patch`, checked with the real
/// `git apply` on files in a temporary folder.
@Suite(.ownThreads) struct PatchWriterTests {
    static func row(
        _ path: String, _ kind: ChangeKind, old: String? = nil, flags: Set<ChangeFlag> = [],
        mode: Int? = nil, was: Int? = nil
    ) -> ChangeRow {
        ChangeRow(
            change: Change(
                changesetId: "c", path: path, kind: kind, flags: flags, oldPath: old, mode: mode,
                baseMode: was))
    }

    static func lines(_ op: DiffLineOp, _ texts: [String]) -> [DiffLine] {
        texts.map { DiffLine(op: op, text: $0) }
    }

    static func added(_ path: String, _ texts: [String]) -> FileDiffReply {
        FileDiffReply(
            path: path,
            hunks: texts.isEmpty
                ? []
                : [
                    DiffHunk(
                        baseStart: 0, baseLines: 0, headStart: 1, headLines: texts.count,
                        lines: lines(.added, texts))
                ])
    }

    static func deleted(_ path: String, _ texts: [String]) -> FileDiffReply {
        FileDiffReply(
            path: path,
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: texts.count, headStart: 0, headLines: 0,
                    lines: lines(.removed, texts))
            ])
    }

    /// Runs Git on a folder of its own, away from the person's own Git settings.
    private static func git(_ arguments: [String], in folder: URL) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": folder.path, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CEILING_DIRECTORIES": folder.deletingLastPathComponent().path,
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    /// Applies `patch` to `files` and returns the files after it.
    private static func apply(_ patch: String, to files: [String: String]) throws
        -> [String: String]
    {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-patch-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for (path, text) in files {
            let file = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let patchFile = folder.appendingPathComponent("x.patch")
        try Data(patch.utf8).write(to: patchFile)
        let (status, said) = try git(["apply", patchFile.path], in: project)
        #expect(status == 0, "\(said)\n\(patch)")
        var after: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: project.path) {
            let file = project.appendingPathComponent(path)
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder)
            if isFolder.boolValue { continue }
            after[path] = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        }
        return after
    }

    // MARK: What Git applies

    @Test func gitAppliesEveryKind() throws {
        let edit = FileDiffReply(
            path: "src/a b.txt",
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: 3, headStart: 1, headLines: 3,
                    lines: Self.lines(.context, ["one\n"]) + Self.lines(.removed, ["two\r\n"])
                        + Self.lines(.added, ["TWO\r\n"]) + Self.lines(.context, ["three"]))
            ])
        let end = FileDiffReply(
            path: "end.txt",
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: 1, headStart: 1, headLines: 2,
                    lines: Self.lines(.removed, ["x"]) + Self.lines(.added, ["x\n", "y"]))
            ])
        let patch = [
            PatchWriter.part(Self.row("src/a b.txt", .modified), diff: edit),
            PatchWriter.part(
                Self.row("logo.png", .modified),
                diff: FileDiffReply(path: "x", hunks: [], binary: true)),
            PatchWriter.part(Self.row("end.txt", .modified), diff: end),
            PatchWriter.part(
                Self.row("new/-x.sh", .added, mode: 0o755), diff: Self.added("x", ["#!/bin/sh\n"])),
            PatchWriter.part(Self.row("empty", .added), diff: Self.added("x", [])),
            PatchWriter.part(
                Self.row("نیم\u{200C}فاصله.txt", .added), diff: Self.added("x", ["a"])),
            PatchWriter.part(Self.row("gone", .deleted), diff: Self.deleted("x", ["bye"])),
            PatchWriter.part(Self.row("moved/to", .renamed, old: "from it"), diff: nil),
            PatchWriter.part(
                Self.row("run.sh", .modeChanged, flags: [.executableAdded], mode: 0o755), diff: nil),
        ].joined()
        let after = try Self.apply(
            patch,
            to: [
                "src/a b.txt": "one\ntwo\r\nthree", "end.txt": "x", "gone": "bye",
                "from it": "same\n", "run.sh": "r", "logo.png": "old",
            ])
        #expect(
            after == [
                "src/a b.txt": "one\nTWO\r\nthree", "end.txt": "x\ny", "new/-x.sh": "#!/bin/sh\n",
                "empty": "", "نیم\u{200C}فاصله.txt": "a", "moved/to": "same\n",
                "run.sh": "r", "logo.png": "old",
            ])
    }

    /// The daemon splits a long hunk into records; Git takes them only as one.
    @Test func hunksWithoutAGapAreJoined() throws {
        let base = (1...8).map { "\($0)\n" }
        let diff = FileDiffReply(
            path: "x",
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: 4, headStart: 1, headLines: 3,
                    lines: Self.lines(.context, Array(base[0..<3])) + Self.lines(.removed, ["4\n"])),
                DiffHunk(
                    baseStart: 4, baseLines: 0, headStart: 4, headLines: 1,
                    lines: Self.lines(.added, ["four\n"])),
                DiffHunk(
                    baseStart: 5, baseLines: 3, headStart: 5, headLines: 3,
                    lines: Self.lines(.context, Array(base[4..<7]))),
            ])
        let patch = PatchWriter.part(Self.row("x", .modified), diff: diff)
        #expect(patch.components(separatedBy: "@@ ").count == 2, "\(patch)")
        #expect(patch.contains("@@ -1,7 +1,7 @@\n"))
        let after = try Self.apply(patch, to: ["x": base.joined()])
        #expect(after == ["x": "1\n2\n3\nfour\n5\n6\n7\n8\n"])
    }

    /// A file that can no longer be run says so, also when its text or its name changed too.
    @Test func aLostExecutableBitIsInThePatch() throws {
        let lines = "old mode 100755\nnew mode 100644\n"
        let diff = FileDiffReply(
            path: "a",
            hunks: [
                DiffHunk(
                    baseStart: 1, baseLines: 1, headStart: 1, headLines: 1,
                    lines: Self.lines(.removed, ["x\n"]) + Self.lines(.added, ["y\n"]))
            ])
        let parts = [
            PatchWriter.part(Self.row("a", .modified, mode: 0o644, was: 0o755), diff: diff),
            PatchWriter.part(Self.row("b", .modeChanged, mode: 0o644, was: 0o755), diff: nil),
            PatchWriter.part(
                Self.row("c", .renamed, old: "d", mode: 0o644, was: 0o755), diff: nil),
        ]
        for part in parts { #expect(part.contains("\n" + lines), "\(part)") }
        let plain = PatchWriter.part(Self.row("a", .modified, mode: 0o600, was: 0o644), diff: diff)
        #expect(!plain.contains("mode"))
        let after = try Self.apply(parts.joined(), to: ["a": "x\n", "b": "b", "d": "d"])
        #expect(after == ["a": "y\n", "b": "b", "c": "d"])
    }

    // MARK: The form

    @Test func anAddedFileWithNoLineBreakAtItsEnd() {
        let text = PatchWriter.part(Self.row("a", .added), diff: Self.added("a", ["x\n", "y"]))
        #expect(
            text == """
                diff --git a/a b/a
                new file mode 100644
                --- /dev/null
                +++ b/a
                @@ -0,0 +1,2 @@
                +x
                +y
                \\ No newline at end of file

                """)
    }

    @Test func aDeletedFile() {
        let text = PatchWriter.part(Self.row("d/a", .deleted), diff: Self.deleted("d/a", ["x\n"]))
        #expect(
            text == """
                diff --git a/d/a b/d/a
                deleted file mode 100644
                --- a/d/a
                +++ /dev/null
                @@ -1,1 +0,0 @@
                -x

                """)
    }

    @Test func whatAPatchCannotHoldIsOneCommentLine() {
        let cases: [(ChangeRow, FileDiffReply?, String)] = [
            (Self.row("b", .modified), FileDiffReply(path: "b", hunks: [], binary: true), "binary"),
            (
                Self.row("b", .modified), FileDiffReply(path: "b", hunks: [], truncated: true),
                "too large"
            ),
            (
                Self.row("b", .added), FileDiffReply(path: "b", hunks: [], reason: "symlink"),
                "symlink"
            ),
            (Self.row("b", .typeChanged), Self.added("b", ["x\n"]), "its type changed"),
            (Self.row("b", .modeChanged, mode: 0o755), nil, "only its permissions changed"),
            // The old permissions are not known, or Git does not keep the difference.
            (Self.row("b", .modeChanged, mode: 0o644), nil, "only its permissions changed"),
            (
                Self.row("b", .modeChanged, mode: 0o600, was: 0o644), nil,
                "only its permissions changed"
            ),
            (Self.row("b", .modified), nil, "no diff"),
            // Bytes that were not UTF-8 reach the diff as U+FFFD: the line is not the file's.
            (Self.row("b", .added), Self.added("b", ["\u{FFFD}\n"]), "not plain UTF-8 text"),
        ]
        for (row, diff, why) in cases {
            #expect(
                PatchWriter.part(row, diff: diff) == "# aviary: b: \(why), not in this patch\n")
        }
    }

    // MARK: Security negative tests

    /// A path of the run that could add a header, leave the project or reach `.git` never
    /// stands in one: the patch has one comment line, and Git finds nothing to apply.
    @Test(arguments: [
        "a\n+++ b/evil", "a\rb", "a\tb", "a\u{1B}[2Jb", "a\u{7F}", "a\u{85}b", "a\u{9B}b",
        "a\u{2028}b", "../x", "a/../../x", "..", "/etc/x", "a//b", "a/", "", "./a", ".git/hooks/x",
        "sub/.GIT/config", "q\"uo\\te", "\"", "a\\b",
        // Swift reads the quote and the mark after it as one character.
        "ci.yml\"\u{301}\\", "ci.yml\"\u{301}", "\u{301}\"\u{20DD}x",
    ])
    func aHostilePathIsNeverInAHeader(path: String) {
        for (kind, old) in [
            (ChangeKind.added, nil), (.modified, nil), (.deleted, nil), (.modeChanged, nil),
            (.renamed, "fine"),
        ] as [(ChangeKind, String?)] {
            let row = Self.row(path, kind, old: old, flags: [.executableAdded], mode: 0o755)
            #expect(!PatchWriter.needsDiff(row))
            let text = PatchWriter.part(row, diff: Self.added(path, ["x\n"]))
            // By bytes: a mark at the start of the name joins the space before it.
            #expect(text.utf8.starts(with: "# aviary: ".utf8))
            #expect(text.unicodeScalars.filter { $0 == "\n" }.count == 1)
            #expect(!text.unicodeScalars.contains { $0 != "\n" && $0.value < 0x20 })
        }
        let renamed = Self.row("fine", .renamed, old: path)
        #expect(PatchWriter.part(renamed, diff: nil).hasPrefix("# aviary: fine: "))
    }

    /// The failing case of the review: Git read the name only up to the quote and made `ci.yml`.
    @Test func aQuoteWithACombiningMarkMakesNoOtherFile() throws {
        let good = PatchWriter.part(Self.row("ok", .added), diff: Self.added("ok", ["x\n"]))
        let bad = PatchWriter.part(
            Self.row("ci.yml\"\u{301}\\", .added), diff: Self.added("x", ["evil\n"]))
        #expect(try Self.apply(bad + good, to: [:]) == ["ok": "x\n"])
    }

    /// The review lists such a file by name only and applies nothing of it; so does the patch,
    /// whatever the diff holds.
    @Test func anExcludedFileIsNeverInThePatch() {
        let kinds: [ChangeKind] = [
            .added, .modified, .deleted, .typeChanged, .modeChanged, .renamed,
        ]
        for kind in kinds {
            let row = Self.row(".env", kind, old: "a", flags: [.notAppliable, .executableAdded])
            #expect(!PatchWriter.needsDiff(row))
            #expect(
                PatchWriter.part(row, diff: Self.added(".env", ["KEY=fake\n"]))
                    == "# aviary: .env: not appliable, not in this patch\n")
        }
    }

    /// A line of the file is a line of the patch and nothing else.
    @Test func aLineCannotCarryAHeader() throws {
        let hostile = Self.added("a", ["x\ndiff --git a/evil b/evil\n"])
        #expect(
            PatchWriter.part(Self.row("a", .added), diff: hostile)
                == "# aviary: a: not plain UTF-8 text, not in this patch\n")
        let text = "--- a/x\n+++ b/evil\n@@ -0,0 +1 @@\n+z\ndiff --git a/evil b/evil\n"
        let lines = text.split(separator: "\n").map { "\($0)\n" }
        let patch = PatchWriter.part(Self.row("a", .added), diff: Self.added("a", lines))
        #expect(try Self.apply(patch, to: [:]) == ["a": text])
    }

    /// A path that starts with a dash is a name after `a/` and `b/`, never an option.
    @Test func aPathWithADashStaysAName() {
        let text = PatchWriter.part(Self.row("-rf", .added), diff: Self.added("-rf", ["x\n"]))
        #expect(text.hasPrefix("diff --git a/-rf b/-rf\n"))
        #expect(text.contains("+++ b/-rf\n"))
    }
}
