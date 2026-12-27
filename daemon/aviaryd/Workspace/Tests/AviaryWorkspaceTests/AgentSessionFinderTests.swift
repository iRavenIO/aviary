import AviaryKit
import Foundation
import Testing

@testable import AviaryWorkspace

/// The session id comes from a file name the agent wrote inside the VM: only a
/// canonical lowercase UUID in the one expected layout is taken.
@Suite struct AgentSessionFinderTests {
    static let a = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    static let b = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"

    static func header(_ path: String, _ size: UInt64 = 10) -> AgentStateFileHeader {
        AgentStateFileHeader(path: path, mode: 0o600, byteCount: size)
    }

    @Test func aCanonicalNameInTheExpectedFolderIsTaken() {
        #expect(
            AgentSessionPattern.claudeProjects.sessionId(
                inPath: ".claude/projects/-work/\(Self.a).jsonl")
                == Self.a)
    }

    @Test func badNamesAreIgnored() {
        let bad = [
            "not-a-uuid",
            Self.a.uppercased(),
            String(Self.a.dropLast()),
            Self.a + "0",
            "0a1b2c3d4e5f4a6b8c7d9e0f1a2b3c4d",
            "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4g",
            "../0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4",
            "..",
            "",
            Self.a + "\n",
            Self.a + " ",
            "$(touch x)-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
        ]
        for name in bad {
            #expect(
                AgentSessionPattern.claudeProjects.sessionId(
                    inPath: ".claude/projects/-work/\(name).jsonl")
                    == nil, "name \(name.debugDescription)")
        }
    }

    @Test func aPathWithSlashOrDotsOrAnOtherLayoutIsIgnored() {
        let paths = [
            ".claude/projects/-work/x/\(Self.a).jsonl",
            ".claude/projects/../\(Self.a).jsonl",
            ".claude/projects/./\(Self.a).jsonl",
            ".claude/projects//\(Self.a).jsonl",
            ".claude/projects/\(Self.a).jsonl",
            ".claude/other/-work/\(Self.a).jsonl",
            ".other/projects/-work/\(Self.a).jsonl",
            "/.claude/projects/-work/\(Self.a).jsonl",
            ".claude/projects/-work/\(Self.a).json",
            ".claude/projects/-work/\(Self.a).jsonl.bak",
            ".claude/projects/-work/../\(Self.a).jsonl",
            ".claude/projects/-work/\(Self.a)/.jsonl",
            ".claude/projects/-work/" + String(repeating: "a", count: 5000) + ".jsonl",
        ]
        for path in paths {
            #expect(
                AgentSessionPattern.claudeProjects.sessionId(inPath: path) == nil,
                "path \(path.prefix(80))")
        }
    }

    /// A file with lines in Claude Code's form, the last one at `time`.
    static func lines(_ time: String, _ extra: String = "") -> Data {
        Data(
            (#"{"type":"user","timestamp":"2026-12-01T09:00:00.000Z"}"# + "\n"
                + #"{"type":"assistant","timestamp":"\#(time)"\#(extra)}"# + "\n").utf8)
    }

    /// Feeds one collected file with its content, in two parts as the stream may cut it.
    static func feed(_ finder: AgentSessionFinder, _ id: String, _ content: Data) {
        finder.collected(Self.header(".claude/projects/p/\(id).jsonl", UInt64(content.count)))
        let cut = content.count / 2
        finder.collectedBytes(content.prefix(cut))
        finder.collectedBytes(content.suffix(from: content.startIndex + cut))
    }

    @Test func anUnchangedFileIsNotTakenAndOneChangedFileIs() {
        let finder = AgentSessionFinder(sessions: .claudeProjects)
        finder.restored(Self.header(".claude/projects/p/\(Self.a).jsonl", 10))
        finder.collected(Self.header(".claude/projects/p/\(Self.a).jsonl", 10))
        finder.collectedBytes(Data(repeating: 0x61, count: 10))
        #expect(finder.sessionId == nil)
        finder.collected(Self.header(".claude/projects/p/\(Self.b).jsonl", 5))
        finder.collectedBytes(Data(repeating: 0x61, count: 5))
        #expect(finder.sessionId == Self.b)
    }

    /// Of two changed files, the one whose last line is newest wins, whatever the
    /// order of the stream.
    @Test func theFileWithTheNewestLastLineWinsInEitherStreamOrder() {
        let newer = Self.lines("2026-12-03T10:00:05.250Z")
        let older = Self.lines("2026-12-03T10:00:05.125Z")
        for order in [[(Self.b, newer), (Self.a, older)], [(Self.a, older), (Self.b, newer)]] {
            let finder = AgentSessionFinder(sessions: .claudeProjects)
            for (id, content) in order { Self.feed(finder, id, content) }
            #expect(finder.sessionId == Self.b)
        }
    }

    /// When several files changed and their times can't be told apart, no id is
    /// taken rather than a guess.
    @Test func severalChangedFilesWithoutATimeGiveNoId() {
        let finder = AgentSessionFinder(sessions: .claudeProjects)
        Self.feed(finder, Self.a, Data("no json here\n".utf8))
        Self.feed(finder, Self.b, Self.lines("2026-12-03T10:00:00Z"))
        #expect(finder.sessionId == nil)
        let tie = AgentSessionFinder(sessions: .claudeProjects)
        Self.feed(tie, Self.a, Self.lines("2026-12-03T10:00:00Z"))
        Self.feed(tie, Self.b, Self.lines("2026-12-03T10:00:00Z"))
        #expect(tie.sessionId == nil)
    }

    /// Guest text: a line that is not JSON, a time that is not a time, or a very long file
    /// changes nothing but the choice.
    @Test func hostileContentIsHarmless() {
        let finder = AgentSessionFinder(sessions: .claudeProjects)
        Self.feed(finder, Self.a, Data(repeating: 0x7B, count: 300_000))
        Self.feed(finder, Self.b, Self.lines("not a time"))
        #expect(finder.sessionId == nil)
        let long = AgentSessionFinder(sessions: .claudeProjects)
        var big = Data(repeating: 0x20, count: 200_000)
        big.append(Self.lines("2026-12-03T11:00:00Z"))
        Self.feed(long, Self.a, big)
        Self.feed(long, Self.b, Self.lines("2026-12-03T10:00:00Z"))
        #expect(long.sessionId == Self.a)
    }

    @Test func aBadNameNeverReplacesAGoodOne() {
        let finder = AgentSessionFinder(sessions: .claudeProjects)
        finder.collected(Self.header(".claude/projects/p/\(Self.a).jsonl"))
        finder.collected(Self.header(".claude/projects/p/../../etc.jsonl"))
        finder.collected(Self.header(".claude/projects/p/\(Self.b.uppercased()).jsonl"))
        #expect(finder.sessionId == Self.a)
    }

    @Test func theSubstitutionKeepsEachArgumentWhole() {
        #expect(
            AgentSessionId.substitute(["--resume", "{session}"], sessionId: Self.a)
                == ["--resume", Self.a])
        #expect(AgentSessionId.substitute(["--resume", "{session}"], sessionId: "a b") == nil)
        #expect(AgentSessionId.substitute(["{session}"], sessionId: "x; rm -rf /") == nil)
    }
}
