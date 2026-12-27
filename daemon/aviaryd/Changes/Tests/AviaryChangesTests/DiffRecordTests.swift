import AviaryKit
import Foundation
import Testing

@testable import AviaryChanges

/// One negative test per record check: each stream holds one bad record and must be refused.
@Suite struct DiffRecordTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let label: String
        let lines: [String]
        let why: String
        var testDescription: String { label }
    }

    static let long = String(repeating: "n", count: 256)
    static let nfc = "caf\u{E9}.txt"
    static let nfd = "cafe\u{301}.txt"
    nonisolated(unsafe) static let symlinkFields: [String: Any] = [
        "headType": "symlink", "headHash": NSNull(), "flags": ["symlink"],
    ]

    static let cases: [Case] = [
        Case(label: "unknown type", lines: [#"{"type":"patch"}"#], why: "type is unknown"),
        Case(label: "not JSON", lines: ["not json"], why: "not a JSON object"),
        Case(
            label: "unknown kind", lines: [Wire.added("a", ["kind": "copied"])],
            why: "kind is unknown"),
        Case(label: "dot-dot part", lines: [Wire.added("a/../b")], why: "dot part"),
        Case(label: "leading dot-dot", lines: [Wire.added("../outside")], why: "dot part"),
        Case(label: "dot part", lines: [Wire.added("./a")], why: "dot part"),
        Case(label: "NUL", lines: [Wire.added("a\u{0}b")], why: "NUL"),
        Case(label: "empty part", lines: [Wire.added("a//b")], why: "empty part"),
        Case(label: "trailing slash", lines: [Wire.added("a/")], why: "empty part"),
        Case(label: "leading slash", lines: [Wire.added("/etc/passwd")], why: "absolute"),
        Case(label: "name over 255 bytes", lines: [Wire.added("d/" + long)], why: "255 bytes"),
        Case(
            label: "path over 4 KiB",
            lines: [
                Wire.added(
                    Array(repeating: String(repeating: "p", count: 200), count: 21)
                        .joined(separator: "/"))
            ],
            why: "too long"),
        Case(label: ".git part", lines: [Wire.added(".git/config")], why: ".git"),
        Case(label: ".GIT part", lines: [Wire.added("sub/.GIT/hooks/pre-commit")], why: ".git"),
        Case(label: ".Git part", lines: [Wire.added(".Git")], why: ".git"),
        Case(label: ".git as from", lines: [renamed("x", from: ".git/HEAD")], why: ".git"),
        Case(
            label: "short hash",
            lines: [Wire.added("a", ["headHash": String(Wire.hashA.dropLast())])],
            why: "64 hex"),
        Case(
            label: "upper-case hash",
            lines: [Wire.added("a", ["headHash": String(repeating: "A", count: 64)])],
            why: "64 hex"),
        Case(
            label: "non-hex hash",
            lines: [Wire.added("a", ["headHash": String(repeating: "g", count: 64)])],
            why: "64 hex"),
        Case(label: "path twice", lines: [Wire.added("a"), Wire.added("a")], why: "twice"),
        Case(
            label: "rename source is another path",
            lines: [Wire.added("a"), renamed("b", from: "a")], why: "twice"),
        Case(
            label: "two paths fold by case",
            lines: [Wire.added("README.md"), Wire.added("Readme.md")], why: "fold"),
        Case(label: "NFC and NFD", lines: [Wire.added(nfc), Wire.added(nfd)], why: "fold"),
        Case(
            label: "summary does not match",
            lines: [Wire.added("a"), Wire.summary(added: 2)], why: "does not match"),
        Case(
            label: "summary count negative",
            lines: [Wire.summary(added: 0, ["ignored": -1])], why: "out of range"),
        Case(
            label: "summary count over the file limit",
            lines: [Wire.summary(added: 0, ["baseEntries": DiffLimits.maxFiles + 1])],
            why: "out of range"),
        Case(label: "negative size", lines: [Wire.added("a", ["headSize": -1])], why: "size"),
        Case(
            label: "mode with setuid", lines: [Wire.added("a", ["headMode": 0o4755])], why: "mode"),
        Case(
            label: "regular file without hash",
            lines: [Wire.added("a", ["headHash": NSNull()])], why: "no hash"),
        Case(
            label: "hash on a symlink",
            lines: [
                Wire.added(
                    "l",
                    [
                        "headType": "symlink", "flags": ["symlink", "notAppliable"],
                        "reason": HelperReason.symlink,
                    ])
            ], why: "not a regular file"),
        Case(
            label: "unknown field", lines: [Wire.added("a", ["command": "rm -rf /"])],
            why: "unknown field"),
        Case(label: "wrong field type", lines: [Wire.added("a", ["headSize": "3"])], why: "type"),
        Case(
            label: "protected flag from the helper",
            lines: [Wire.added("a", ["flags": ["protected"]])], why: "flag"),
        Case(label: "unknown flag", lines: [Wire.added("a", ["flags": ["trusted"]])], why: "flag"),
        Case(
            label: "repeated flag", lines: [Wire.added("a", ["flags": ["binary", "binary"]])],
            why: "flag"),
        Case(
            label: "reason without notAppliable",
            lines: [Wire.added("a", ["reason": HelperReason.symlink])], why: "reason"),
        Case(
            label: "unknown reason",
            lines: [Wire.added("a", ["flags": ["notAppliable"], "reason": "trust me"])],
            why: "reason"),
        Case(
            label: "symlink not marked not appliable",
            lines: [Wire.added("l", symlinkFields)], why: "not appliable"),
        Case(
            label: "symlink flag without a symlink",
            lines: [Wire.added("a", ["flags": ["symlink"]])], why: "symlink and special"),
        Case(
            label: "excluded name with a hash",
            lines: [
                Wire.added(
                    ".env",
                    [
                        "flags": ["notAppliable"], "reason": "an environment file",
                        "headMode": NSNull(), "headSize": NSNull(),
                    ])
            ], why: "more than its name"),
        Case(
            label: "path in a VM-local folder", lines: [Wire.added("node_modules/x/index.js")],
            why: "VM-local"),
        Case(
            label: "deletion with a head", lines: [Wire.added("a", ["kind": "deleted"])],
            why: "deletion"),
        Case(
            label: "pathBase64 that is UTF-8",
            lines: [Wire.added("", ["path": NSNull(), "pathBase64": "YWJj"])], why: "UTF-8"),
        Case(
            label: "pathBase64 not base64",
            lines: [Wire.added("", ["path": NSNull(), "pathBase64": "%%%"])], why: "base64"),
        Case(
            label: "path and pathBase64", lines: [Wire.added("a", ["pathBase64": "/w=="])],
            why: "both"),
        Case(
            label: "pathBase64 not marked not appliable",
            lines: [Wire.added("", ["path": NSNull(), "pathBase64": "/w=="])], why: "not UTF-8"),
        Case(
            label: "pathBase64 with a dot-dot part",
            lines: [Wire.added("", badName(["path": NSNull(), "pathBase64": "Li4v/w=="]))],
            why: "dot part"),
        Case(
            label: "record after the summary",
            lines: [Wire.summary(), Wire.added("a")], why: "after the last record"),
        Case(
            label: "limit for an unknown limit", lines: [#"{"type":"limit","limit":"x","max":1}"#],
            why: "unknown limit"),
    ]

    static func renamed(_ path: String, from: String) -> String {
        Wire.added(
            path,
            [
                "kind": "renamed", "from": from, "baseType": "file", "baseHash": Wire.hashA,
                "baseMode": 420, "baseSize": 3,
            ])
    }

    static func badName(_ extra: [String: Any]) -> [String: Any] {
        extra.merging(
            ["flags": ["hiddenChars", "notAppliable"], "reason": HelperReason.badName]
        ) { a, _ in a }
    }

    @Test(arguments: cases) func badRecordIsRefused(_ c: Case) {
        let failure = Wire.check(c.lines + [Wire.summary(added: 1)])
        #expect(failure?.kind == .badRecord, "\(c.label): \(String(describing: failure))")
        #expect(
            failure?.message.contains(c.why) == true, "\(c.label): \(String(describing: failure))")
    }

    // MARK: What passes

    @Test func validStreamPasses() {
        #expect(Wire.check([Wire.added("a"), Wire.summary(added: 1)]) == nil)
    }

    @Test func caseRenameAcrossDeleteAndAddPasses() {
        let deleted = Wire.json([
            "type": "change", "kind": "deleted", "path": "README.md", "baseType": "file",
            "baseHash": Wire.hashB, "baseMode": 420, "baseSize": 3,
        ])
        let summary = Wire.summary(added: 1, ["changes": 2, "deleted": 1])
        #expect(Wire.check([deleted, Wire.added("Readme.md"), summary]) == nil)
    }

    @Test func pathBase64AsTheHelperDefinesItPasses() throws {
        var checker = TreeRecordChecker(start: Wire.start())
        let line = Wire.added("", Self.badName(["path": NSNull(), "pathBase64": "YS//"]))
        try checker.take(Array(line.utf8))
        try checker.take(Array(Wire.summary(added: 1, ["notAppliable": 1]).utf8))
        let out = try checker.finish(status: 0)
        let path = try #require(out.changes.first?.path)
        #expect(path.bytes == [0x61, 0x2F, 0xFF])
        #expect(path.text == nil)
        #expect(path.storedKey == "/base64:YS//")
        #expect(DiffPath.bytes(ofStored: path.storedKey) == path.bytes)
    }

    @Test func emptyFileGetsTheEmptyHash() throws {
        var checker = TreeRecordChecker(start: Wire.start())
        try checker.take(Array(Wire.added("e", ["headHash": NSNull(), "headSize": 0]).utf8))
        try checker.take(Array(Wire.summary(added: 1).utf8))
        let out = try checker.finish(status: 0)
        #expect(out.changes.first?.headHash == TreeRecordChecker.emptyHash)
    }

    @Test func missingSummaryFails() {
        var checker = TreeRecordChecker(start: Wire.start())
        #expect(throws: DiffFailure.self) {
            try checker.take(Array(Wire.added("a").utf8))
            _ = try checker.finish(status: 0)
        }
    }

    @Test func limitRecordNeedsStatusThree() throws {
        let line = #"{"type":"limit","limit":"files","max":200000}"#
        var checker = TreeRecordChecker(start: Wire.start())
        try checker.take(Array(line.utf8))
        #expect(
            throws: DiffFailure(
                .helperFailed, "av-diff wrote a limit record and ended with status 0.")
        ) {
            _ = try checker.finish(status: 0)
        }
        do {
            _ = try checker.finish(status: 3)
            Issue.record("a limit must fail")
        } catch {
            #expect(error.kind == .limit(name: "files", max: 200_000))
        }
    }

    @Test func aviaryFilesAreRefused() {
        var start = Wire.start()
        start.aviaryFiles = [".aviary"]
        let failure = Wire.check(
            [Wire.added(".aviary/state.json"), Wire.summary(added: 1)], start: start)
        #expect(failure?.message.contains("Aviary's own") == true)
        #expect(Wire.check([Wire.added(".aviaryx"), Wire.summary(added: 1)], start: start) == nil)
    }
}
