import Foundation
import Testing

@testable import AviaryKit

/// `Event.requestClass` and `Event.mcpServers` (amendment C44) read a stored `context` event and
/// refuse a value that breaks a bound, so the app never shows a wrong share.
@Suite struct ContextUseTests {
    static func event(
        kind: EventKind = .context, _ attrs: [String: RecordJSON]
    ) -> Event {
        Event(
            runId: RunID(ulid: ULID(value: 1)), id: 1, ts: 1, kind: kind, source: .hostGateway,
            trust: .host, summary: "m", status: .ok, attrs: .object(attrs))
    }

    static func group(_ server: String, _ tools: Int64, _ bytes: Int64) -> RecordJSON {
        .object(["server": .string(server), "tools": .int(tools), "bytes": .int(bytes)])
    }

    @Test func goodValuesAreRead() {
        let e = Self.event([
            "requestClass": .string("compaction"), "mcpToolDefsBytes": .int(30),
            "mcpServers": .array([Self.group("github", 2, 20), Self.group("other", 1, 10)]),
        ])
        #expect(e.requestClass == .compaction)
        #expect(
            e.mcpServers == [
                MCPServerUse(server: "github", tools: 2, bytes: 20),
                MCPServerUse(server: "other", tools: 1, bytes: 10),
            ])
    }

    @Test func anOlderEventHasNone() {
        let e = Self.event(["contextWindow": .int(200_000)])
        #expect(e.requestClass == nil && e.mcpServers.isEmpty)
        let noAttrs = Event(
            runId: RunID(ulid: ULID(value: 1)), id: 1, ts: 1, kind: .context, source: .hostGateway,
            trust: .host, summary: "m", status: .ok)
        #expect(noAttrs.requestClass == nil && noAttrs.mcpServers.isEmpty)
    }

    /// Security negative test: every bad form gives no class or no list, never a crash.
    @Test func badValuesAreRefused() {
        for value: RecordJSON in [
            .string("Main"), .string("sidechain"), .string(" main"), .int(1), .null,
        ] {
            #expect(Self.event(["requestClass": value]).requestClass == nil)
        }
        #expect(Self.event(kind: .user, ["requestClass": .string("main")]).requestClass == nil)
        let over = (0..<33).map { Self.group("s\($0)", 1, 1) }
        let max = (0..<32).map { Self.group("s\($0)", 1, 1) }
        #expect(
            Self.event(["mcpToolDefsBytes": .int(32), "mcpServers": .array(max)]).mcpServers.count
                == 32)
        let bad: [(String, [String: RecordJSON])] = [
            ("33 groups", ["mcpToolDefsBytes": .int(33), "mcpServers": .array(over)]),
            (
                "negative tools",
                ["mcpToolDefsBytes": .int(1), "mcpServers": .array([Self.group("a", -1, 1)])]
            ),
            (
                "negative bytes",
                ["mcpToolDefsBytes": .int(-1), "mcpServers": .array([Self.group("a", 1, -1)])]
            ),
            (
                "control",
                ["mcpToolDefsBytes": .int(1), "mcpServers": .array([Self.group("a\u{1}b", 1, 1)])]
            ),
            (
                "non-ASCII",
                ["mcpToolDefsBytes": .int(1), "mcpServers": .array([Self.group("alphä", 1, 1)])]
            ),
            (
                "long",
                [
                    "mcpToolDefsBytes": .int(1),
                    "mcpServers": .array([Self.group(String(repeating: "a", count: 65), 1, 1)]),
                ]
            ),
            (
                "sum differs",
                ["mcpToolDefsBytes": .int(2), "mcpServers": .array([Self.group("a", 1, 1)])]
            ),
            ("no sum", ["mcpServers": .array([Self.group("a", 1, 1)])]),
            (
                "overflow",
                [
                    "mcpToolDefsBytes": .int(1),
                    "mcpServers": .array([Self.group("a", 1, .max), Self.group("b", 1, 2)]),
                ]
            ),
            (
                "extra field",
                [
                    "mcpToolDefsBytes": .int(1),
                    "mcpServers": .array([
                        .object([
                            "server": .string("a"), "tools": .int(1), "bytes": .int(1),
                            "tool": .string("x"),
                        ])
                    ]),
                ]
            ),
            ("not an object", ["mcpToolDefsBytes": .int(1), "mcpServers": .array([.string("a")])]),
            ("a string", ["mcpToolDefsBytes": .int(1), "mcpServers": .string("a")]),
            ("empty", ["mcpToolDefsBytes": .int(0), "mcpServers": .array([])]),
        ]
        for (name, attrs) in bad {
            #expect(Self.event(attrs).mcpServers.isEmpty, "\(name)")
        }
    }
}
