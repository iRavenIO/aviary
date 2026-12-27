import AviaryKit
import Foundation
import Testing

@testable import AviaryWorkspace

/// The pattern of dated folders: the path and its file name come from the
/// guest, so only `.codex/sessions/<yyyy>/<mm>/<dd>/rollout-<stamp>-<uuid>.jsonl` is taken.
@Suite struct AgentSessionFinderCodexTests {
    static let a = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    static let b = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
    static let stamp = "2026-12-06T10-30-00"

    static func path(_ id: String = a, stamp: String = stamp) -> String {
        ".codex/sessions/2026/12/06/rollout-\(stamp)-\(id).jsonl"
    }

    static func id(_ path: String) -> String? {
        AgentSessionPattern.codexRollouts.sessionId(inPath: path)
    }

    @Test func aRolloutPathGivesItsUUID() {
        #expect(Self.id(Self.path()) == Self.a)
        #expect(Self.id(Self.path(stamp: "2026-12-06T10:30:00.123")) == Self.a)
        #expect(Self.id(Self.path(stamp: "1")) == Self.a)
    }

    @Test func eachLayoutTakesOnlyItsOwnPaths() {
        #expect(AgentSessionPattern.claudeProjects.sessionId(inPath: Self.path()) == nil)
        let claude = ".claude/projects/-work/\(Self.a).jsonl"
        #expect(Self.id(claude) == nil)
        #expect(AgentSessionPattern.claudeProjects.sessionId(inPath: claude) == Self.a)
    }

    @Test func pathsThatLeaveTheSessionFolderOrBreakTheLayoutGiveNil() {
        let name = "rollout-\(Self.stamp)-\(Self.a).jsonl"
        let paths = [
            "/.codex/sessions/2026/12/06/\(name)",
            "/etc/\(name)",
            ".codex/sessions/2026/12/../\(name)",
            ".codex/sessions/../../2026/12/06/\(name)",
            "../.codex/sessions/2026/12/06/\(name)",
            ".codex/sessions/2026/12/06/../\(name)",
            ".codex/sessions/2026/12/06/x/\(name)",
            ".codex/sessions/2026/12/\(name)",
            ".codex/sessions/2026/12/06//\(name)",
            ".codex/sessions/./12/06/\(name)",
            ".codex/other/2026/12/06/\(name)",
            ".other/sessions/2026/12/06/\(name)",
            ".codex/sessions/26/12/06/\(name)",
            ".codex/sessions/2026/1/06/\(name)",
            ".codex/sessions/2026/12/6/\(name)",
            ".codex/sessions/20x6/12/06/\(name)",
            ".codex/sessions/2026/12/06/\(name).bak",
            ".codex/sessions/2026/12/06/\(name)/",
            ".codex/sessions/2026/12/06/rollout-\(Self.stamp)-\(Self.a).json",
            "",
        ]
        for path in paths {
            #expect(Self.id(path) == nil, "path \(path.debugDescription)")
        }
    }

    @Test func malformedNamesGiveNil() {
        let names = [
            "rollout-\(Self.a).jsonl",
            "rollout--\(Self.a).jsonl",
            "rollout-\(Self.stamp)\(Self.a).jsonl",
            "rollout-\(Self.stamp)_\(Self.a).jsonl",
            "Rollout-\(Self.stamp)-\(Self.a).jsonl",
            "rollout\(Self.stamp)-\(Self.a).jsonl",
            "x-rollout-\(Self.stamp)-\(Self.a).jsonl",
            "rollout-\(Self.stamp)-\(Self.a.uppercased()).jsonl",
            "rollout-\(Self.stamp)-\(Self.a)0.jsonl",
            "rollout-\(Self.stamp)-\(String(Self.a.dropLast())).jsonl",
            "rollout-\(Self.stamp)-0a1b2c3d4e5f4a6b8c7d9e0f1a2b3c4d.jsonl",
            "rollout-\(Self.stamp)-0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4g.jsonl",
            "rollout-\(Self.stamp)-\(Self.a) .jsonl",
            "rollout-\(Self.stamp)-\(Self.a)\n.jsonl",
            ".jsonl",
            "rollout-.jsonl",
        ]
        for name in names {
            #expect(
                Self.id(".codex/sessions/2026/12/06/\(name)") == nil,
                "name \(name.debugDescription)")
        }
    }

    /// The stamp takes only `[0-9T:.-]`: no letter, space, slash, NUL, shell character,
    /// non-ASCII digit or link-like text.
    @Test func extraCharactersInTheStampGiveNil() {
        let stamps = [
            "2026-12-06t10-30-00", "2026-12-06 10-30-00", "2026-12-06T10-30-00Z",
            "2026_12_06", "$(touch x)", "a", "2026\u{0}", "2026\\06", "\u{0661}\u{0662}",
            "2026->x", "~", "2026,06", "2026\u{FF10}",
        ]
        for stamp in stamps {
            #expect(Self.id(Self.path(stamp: stamp)) == nil, "stamp \(stamp.debugDescription)")
        }
    }

    @Test func aLongPathGivesNil() {
        let prefix = ".codex/sessions/2026/12/06/rollout-"
        let suffix = "-\(Self.a).jsonl"
        let fits = String(repeating: "1", count: 4096 - prefix.utf8.count - suffix.utf8.count)
        #expect(Self.id(prefix + fits + suffix) == Self.a)
        #expect(Self.id(prefix + fits + "1" + suffix) == nil)
        #expect(Self.id(prefix + String(repeating: "1", count: 100_000) + suffix) == nil)
    }

    /// A file with lines in the rollout form, the last one at `time`.
    static func lines(_ time: String) -> Data {
        Data(
            (#"{"timestamp":"2026-12-06T09:00:00.000Z","type":"session_meta"}"# + "\n"
                + #"{"timestamp":"\#(time)","type":"response_item"}"# + "\n").utf8)
    }

    static func feed(_ finder: AgentSessionFinder, _ path: String, _ content: Data) {
        let size = UInt64(content.count)
        finder.collected(AgentStateFileHeader(path: path, mode: 0o600, byteCount: size))
        finder.collectedBytes(content)
    }

    @Test func theFinderTakesTheNewestRolloutAndIgnoresClaudePaths() {
        let finder = AgentSessionFinder(sessions: .codexRollouts)
        Self.feed(finder, Self.path(Self.a), Self.lines("2026-12-06T10:00:00.000Z"))
        Self.feed(finder, Self.path(Self.b), Self.lines("2026-12-06T11:00:00.000Z"))
        Self.feed(
            finder, ".claude/projects/p/\(Self.a).jsonl", Self.lines("2026-12-06T12:00:00.000Z"))
        #expect(finder.sessionId == Self.b)
    }

    @Test func aClaudeFinderIgnoresRollouts() {
        let finder = AgentSessionFinder(sessions: .claudeProjects)
        Self.feed(finder, Self.path(), Self.lines("2026-12-06T10:00:00.000Z"))
        #expect(finder.sessionId == nil)
    }

    @Test func anUnchangedRolloutIsNotTaken() {
        let finder = AgentSessionFinder(sessions: .codexRollouts)
        let content = Self.lines("2026-12-06T10:00:00.000Z")
        finder.restored(
            AgentStateFileHeader(path: Self.path(), mode: 0o600, byteCount: UInt64(content.count)))
        Self.feed(finder, Self.path(), content)
        #expect(finder.sessionId == nil)
    }

    /// An oversized file keeps only its tail in memory and a huge stated size is only a number.
    @Test func anOversizedRolloutKeepsOnlyItsTail() {
        let finder = AgentSessionFinder(sessions: .codexRollouts)
        finder.collected(AgentStateFileHeader(path: Self.path(), mode: 0o600, byteCount: .max))
        let junk = Data(repeating: UInt8(ascii: "x"), count: AgentSessionFinder.tailBytes)
        for _ in 0..<8 { finder.collectedBytes(junk) }
        finder.collectedBytes(Self.lines("2026-12-06T10:00:00.000Z"))
        #expect(finder.sessionId == Self.a)
        Self.feed(finder, Self.path(Self.b), Self.lines("2026-12-06T11:00:00.000Z"))
        #expect(finder.sessionId == Self.b)
    }
}
