import Testing

@testable import AviaryKit

/// The `sessions` block of an agent definition. A pattern comes from a
/// definition; the paths it is held against come from the guest.
@Suite struct AgentSessionPatternTests {
    static let id = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

    private func pattern(_ text: String, root: String = ".a/s") throws -> AgentSessionPattern {
        try #require(AgentSessionPattern(root: root, pattern: text))
    }

    @Test func eachPlaceholderTakesWhatItSays() throws {
        for (text, path, found) in [
            ("{session}.json", "\(Self.id).json", true),
            ("{session}.json", "x\(Self.id).json", false),
            ("{session}", "\(Self.id)", true),
            ("ses_{session}", "ses_\(Self.id)", true),
            ("{digits:4}-{session}", "2026-\(Self.id)", true),
            ("{digits:4}-{session}", "202-\(Self.id)", false),
            ("{digits:4}-{session}", "20260-\(Self.id)", false),
            ("{digits:2}/{session}", "\u{0661}/\(Self.id)", false),
            ("{stamp}-{session}", "2026-12-06T10:30:00.1-\(Self.id)", true),
            ("{stamp}-{session}", "-\(Self.id)", false),
            ("{stamp}-{session}", "now-\(Self.id)", false),
            ("{session}{stamp}", "\(Self.id)12", true),
            ("{folder}/{session}", "any name/\(Self.id)", true),
            ("{folder}/{session}", "../\(Self.id)", false),
            ("{folder}/{session}", "/\(Self.id)", false),
            ("{folder}/{session}", "a/b/\(Self.id)", false),
            ("{session}", "\(Self.id)/", false),
            ("{session}", Self.id.uppercased(), false),
        ] {
            let given = try pattern(text).sessionId(inPath: ".a/s/" + path)
            #expect(given == (found ? Self.id : nil), "\(text) and \(path)")
        }
    }

    @Test func onlyAPathBelowTheRootCounts() throws {
        let sessions = try pattern("{session}")
        #expect(sessions.sessionId(inPath: ".a/s/\(Self.id)") == Self.id)
        for path in ["/.a/s/", ".a/", ".a/sx/", "../.a/s/", ".a/s//", ""] {
            #expect(sessions.sessionId(inPath: path + Self.id) == nil, "\(path)")
        }
    }

    @Test func aPatternThatCannotBeReadIsRefused() {
        for text in [
            "", "x", "{folder}", "{session}/x", "{session}{session}", "{session}/{session}",
            "{folder}x/{session}", "{stamp}{stamp}{session}", "{digits:0}{session}",
            "{digits:12}{session}", "{digits}{session}", "{other}{session}", "{session", "session}",
            "a}{session}", "/{session}", "../{session}", "a//{session}", "{session}/",
            String(repeating: "a", count: 300) + "{session}",
        ] {
            #expect(AgentSessionPattern(root: ".a", pattern: text) == nil, "\(text)")
        }
        for root in ["", "/a", "a/", "a/../b", ".", "a\u{0}b"] {
            #expect(AgentSessionPattern(root: root, pattern: "{session}") == nil, "\(root)")
        }
    }
}
