import AviaryKit
import Foundation
import Testing

@testable import AviaryGateway

/// The keys on a `context` record: `requestClass` in attrs and the
/// `mcpServers` list. The daemon does not trust the helper, so it checks every bound of
/// `gateway/internal/wire/event.go` again; each refusal has a good control.
@Suite struct ContextEventWireTests {
    /// One line of the fixture: line 0 is the context event, line 1 the same with the cache keys.
    static func fixture(line: Int = 0) throws -> [UInt8] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("tests/fixtures/gateway/context-event.json")
        var bytes = Array(try Data(contentsOf: url))
        while bytes.last == 0x0A { bytes.removeLast() }
        let lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false)
        return Array(lines[line])
    }

    static func body(
        kind: String = "context", attrs: String = #""mcpToolDefsBytes":30"#, list: String? = nil
    ) -> [UInt8] {
        var text =
            #"{"version":1,"type":"event","body":{"ts":1,"kind":""# + kind
            + #"","origin":"response","status":"ok","summary":"m","attrs":{"# + attrs + "}"
        if let list { text += #","mcpServers":"# + list }
        return Array((text + "}}").utf8)
    }

    static func group(_ server: String, _ tools: String = "1", _ bytes: String = "10") -> String {
        #"{"server":"# + server + #","tools":"# + tools + #","bytes":"# + bytes + "}"
    }

    private func decoded(_ payload: [UInt8]) throws -> GatewayEvent {
        guard case .event(let e) = try GatewayWire.decodeRecord(payload) else {
            throw GatewayWireError(.schema, "not an event")
        }
        return e
    }

    private func refused(_ payload: [UInt8]) -> Bool {
        do {
            _ = try GatewayWire.decodeRecord(payload)
            return false
        } catch {
            return error.kind != .unknownType
        }
    }

    /// The fixture is the Go side's encoding (gateway/internal/wire/context_c44_test.go).
    @Test func theGoFixtureDecodes() throws {
        let e = try decoded(Self.fixture())
        #expect(e.attrs["requestClass"] == .string("subagent"))
        #expect(
            e.mcpServers == [
                MCPServerUse(server: "github", tools: 2, bytes: 200),
                MCPServerUse(server: "other", tools: 1, bytes: 100),
            ])
    }

    /// The Go side's line with all five cache keys decodes.
    @Test func theGoFixtureWithTheCacheKeysDecodes() throws {
        let e = try decoded(Self.fixture(line: 1))
        #expect(e.attrs["cacheState"] == .string("hit"))
        #expect(e.attrs["cacheWrite5mTokens"] == .int(10))
        #expect(e.attrs["cacheWrite1hTokens"] == .int(20))
        #expect(e.attrs["sinceLastMs"] == .int(5))
        #expect(e.attrs["cacheExpectedTokens"] == .int(30))
    }

    /// The Go side's third line carries the three fold keys.
    @Test func theGoFixtureWithTheFoldKeysDecodes() throws {
        let e = try decoded(Self.fixture(line: 2))
        #expect(e.attrs["foldReason"] == .string("expired"))
        #expect(e.attrs["foldedTurns"] == .int(3))
        #expect(e.attrs["foldedBytes"] == .int(4096))
    }

    @Test func theFoldKeysAreChecked() throws {
        for w in ["expired", "full", "kept"] {
            #expect(!refused(Self.body(attrs: "\"foldReason\":\"\(w)\",\"foldedTurns\":1")))
        }
        for bad in [
            #""foldReason":"Full""#, #""foldReason":"""#, #""foldReason":1"#,
            #""foldedTurns":"3""#, #""foldedBytes":-1"#, #""foldedBytes":1.5"#,
        ] {
            #expect(refused(Self.body(attrs: bad)), "\(bad)")
        }
    }

    @Test func anOlderEventWithoutTheKeysDecodes() throws {
        let e = try decoded(Self.body())
        #expect(e.mcpServers.isEmpty && e.attrs["requestClass"] == nil)
        for c in RequestClass.allCases {
            let e = try decoded(Self.body(attrs: #""requestClass":""# + c.rawValue + "\""))
            #expect(e.attrs["requestClass"] == .string(c.rawValue))
        }
    }

    /// Security negative test: an unknown class, another case, spaces and a number are refused.
    @Test func aBadClassIsRefused() {
        for value in [#""sidechain""#, #""Main""#, #"" main""#, #""main ""#, "1", #""""#] {
            #expect(refused(Self.body(attrs: #""requestClass":"# + value)), "\(value)")
        }
    }

    /// The five cache keys decode; a bad word, a wrong type and a
    /// negative number are refused.
    @Test func theCacheKeysAreChecked() throws {
        let good =
            #""cacheWrite5mTokens":10,"cacheWrite1hTokens":20,"sinceLastMs":5,"#
            + #""cacheExpectedTokens":30,"cacheState":"hit""#
        let e = try decoded(Self.body(attrs: good))
        #expect(e.attrs["cacheState"] == .string("hit") && e.attrs["sinceLastMs"] == .int(5))
        for w in ["none", "first", "hit", "miss"] {
            #expect(!refused(Self.body(attrs: "\"cacheState\":\"\(w)\"")))
        }
        for bad in [
            #""cacheState":"Hit""#, "\"cacheState\":\"\"", #""cacheState":1"#,
            #""sinceLastMs":-1"#, #""cacheExpectedTokens":"5""#, #""cacheWrite1hTokens":1.5"#,
        ] {
            #expect(refused(Self.body(attrs: bad)), "\(bad)")
        }
    }

    /// Security negative test: 33 groups, a negative or zero count, a bad name, a duplicate, a
    /// wrong sum, an unknown field, a missing field, an empty list and a list on another kind are
    /// refused; the same list with good values decodes.
    @Test func aBadListIsRefused() throws {
        let good = [Self.group(#""a""#, "2", "20"), Self.group(#""b-_9""#)].joined(separator: ",")
        let control = try decoded(Self.body(list: "[" + good + "]"))
        #expect(control.mcpServers.count == 2)
        let max = (0..<32).map { Self.group("\"s\($0)\"", "1", "1") }.joined(separator: ",")
        #expect(
            try decoded(Self.body(attrs: #""mcpToolDefsBytes":32"#, list: "[" + max + "]"))
                .mcpServers.count == 32)
        let over = (0..<33).map { Self.group("\"s\($0)\"", "1", "1") }.joined(separator: ",")
        let bad: [(String, [UInt8])] = [
            ("33 groups", Self.body(attrs: #""mcpToolDefsBytes":33"#, list: "[" + over + "]")),
            ("negative tools", Self.body(list: "[" + Self.group(#""a""#, "-1", "30") + "]")),
            ("zero tools", Self.body(list: "[" + Self.group(#""a""#, "0", "30") + "]")),
            (
                "negative bytes",
                Self.body(
                    attrs: #""mcpToolDefsBytes":0"#,
                    list: "[" + Self.group(#""a""#, "1", "-1") + "]")
            ),
            ("fraction", Self.body(list: "[" + Self.group(#""a""#, "1.5", "30") + "]")),
            ("control", Self.body(list: "[" + Self.group(#""a\u0001b""#, "1", "30") + "]")),
            ("non-ASCII", Self.body(list: "[" + Self.group(#""alphä""#, "1", "30") + "]")),
            ("space", Self.body(list: "[" + Self.group(#""a b""#, "1", "30") + "]")),
            ("empty name", Self.body(list: "[" + Self.group(#""""#, "1", "30") + "]")),
            (
                "65 bytes",
                Self.body(
                    list: "["
                        + Self.group("\"" + String(repeating: "a", count: 65) + "\"", "1", "30")
                        + "]")
            ),
            (
                "duplicate",
                Self.body(
                    list: "[" + Self.group(#""a""#, "1", "15") + ","
                        + Self.group(#""a""#, "1", "15") + "]")
            ),
            ("sum differs", Self.body(list: "[" + Self.group(#""a""#, "1", "29") + "]")),
            (
                "no size key",
                Self.body(attrs: #""contextWindow":1"#, list: "[" + Self.group(#""a""#) + "]")
            ),
            (
                "unknown field",
                Self.body(list: #"[{"server":"a","tools":1,"bytes":30,"tool":"x"}]"#)
            ),
            ("missing field", Self.body(list: #"[{"server":"a","tools":1}]"#)),
            (
                "duplicate key",
                Self.body(list: #"[{"server":"a","server":"b","tools":1,"bytes":30}]"#)
            ),
            ("empty list", Self.body(list: "[]")),
            ("null", Self.body(list: "null")),
            ("an object", Self.body(list: "{}")),
            ("a string item", Self.body(list: #"["a"]"#)),
            (
                "another kind",
                Self.body(kind: "user", list: "[" + Self.group(#""a""#, "1", "30") + "]")
            ),
        ]
        for (name, payload) in bad {
            #expect(refused(payload), "\(name)")
        }
    }

    /// Security negative test: a list far over the bound stops at the 33rd entry, before the rest
    /// is read, and never crashes.
    @Test func aHugeListStopsEarly() {
        let many = Array(repeating: Self.group(#""a""#), count: 5000).joined(separator: ",")
        #expect(refused(Self.body(list: "[" + many + "]")))
    }
}
