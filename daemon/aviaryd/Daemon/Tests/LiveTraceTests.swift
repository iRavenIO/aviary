import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTrace
import Foundation
import Synchronization
import Testing

@testable import aviaryd

/// The trace of a run from the log of this Mac to a stand-in of the server.
@Suite struct LiveTraceTests {
    private static let odin = "https://odin.example.com"
    private static let prompt = "PRIVATE-prompt about /p/shop/secret.ts"

    private static func open() async throws -> (AviaryDatabase, URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/p/shop', 'shop', 1, 5)
                    """)
        }
        return (database, home)
    }

    /// Makes a run with the setting, lets it work, and ends it.
    private static func run(
        _ database: AviaryDatabase, _ setting: TraceSetting, gateway: Bool = false
    ) async throws -> RunID {
        let id = RunID(generator: ULIDGenerator())
        let records = StoredRunRecords(
            database: database, now: { 5 }, traceMark: { LiveTrace.mark($0, setting) })
        let address: RecordJSON = .object(["address": .string("https://gate.example.com")])
        try await records.insert(
            Run(
                id: id, projectId: "p-abc123", agentId: "codex", state: .queued,
                cwd: "/p/shop", profile: "default", filesystemMode: .isolated, guestUser: .agent,
                networkMode: .allowlist, changeApply: .manual,
                effectiveConfig: gateway
                    ? .object(["run": .object(["agent": .object(["modelGateway": address])])])
                    : nil))
        try await records.move(id, to: .starting, startedAt: nil, endedAt: nil)
        try await records.move(id, to: .running, startedAt: 10, endedAt: nil)
        try await database.write { db in
            func add(
                _ kind: EventKind, _ attrs: [String: RecordJSON], tool: String? = nil,
                _ status: EventStatus = .ok
            ) throws {
                _ = try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: 11, kind: kind, source: .hostGateway, trust: .host,
                        toolUseId: tool, summary: prompt, status: status, attrs: .object(attrs)))
            }
            try add(.user, [:])
            try add(.context, ["model": .string("gpt-5"), "outputTokens": .int(3)])
            try add(
                .tool, ["phase": .string("call"), "tool": .string("Bash")], tool: "t", .running)
            try add(.tool, ["phase": .string("result")], tool: "t")
            try add(.net, ["host": .string("shop.example.com")])
        }
        try await records.move(id, to: .completed, startedAt: nil, endedAt: 20)
        return id
    }

    /// Everything that reached the server, as text.
    private static func sent(_ database: AviaryDatabase, _ setting: TraceSetting) async throws
        -> (TraceState, String)
    {
        let got = Mutex("")
        let sender = TraceSender(
            store: StoredTrace(database: database), setting: { setting }, key: { "key-1" },
            call: { request in
                got.withLock { $0 += String(decoding: request.httpBody ?? Data(), as: UTF8.self) }
                return request.httpMethod == "POST"
                    ? TraceAnswer(status: 202)
                    : TraceAnswer(status: 200, body: Data(#"{"saga":{"enabled":true}}"#.utf8))
            })
        let state = try await sender.pass()
        return (state, got.withLock { $0 })
    }

    @Test func factsLeaveWithoutTextAndOnlyOnce() async throws {
        let (database, home) = try await Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let setting = TraceSetting(level: .facts, address: Self.odin)
        let old = try await Self.run(database, TraceSetting(level: .off, address: Self.odin))
        let id = try await Self.run(database, setting)
        let (state, text) = try await Self.sent(database, setting)
        #expect(state == .upToDate)
        #expect(text.contains(id.rawValue) && !text.contains(old.rawValue))
        for want in ["invoke_agent", "gpt-5", "Bash", "prompt"] { #expect(text.contains(want)) }
        for never in ["PRIVATE", "shop", "secret.ts", "key-1"] { #expect(!text.contains(never)) }
        #expect(!text.contains("aviary.reported_by"))
        #expect(try await Self.sent(database, setting).1.isEmpty)
    }

    @Test func contentHasTheTextAndAGatewayIsNamed() async throws {
        let (database, home) = try await Self.open()
        defer { try? FileManager.default.removeItem(at: home) }
        let setting = TraceSetting(level: .content, address: Self.odin)
        _ = try await Self.run(database, setting, gateway: true)
        let text = try await Self.sent(database, setting).1
        #expect(text.contains("PRIVATE-prompt") && text.contains("aviary.reported_by"))
    }

    @Test func aRunHasNoMarkWhenNothingMayLeave() {
        let id = RunID(generator: ULIDGenerator())
        #expect(LiveTrace.mark(id, LiveTrace.setting(nil)) == nil)
        #expect(LiveTrace.mark(id, TraceSetting(level: .facts, address: "")) == nil)
        #expect(LiveTrace.mark(id, TraceSetting(level: .facts, address: "http://a.b")) == nil)
        #expect(LiveTrace.mark(id, TraceSetting(level: .facts, address: Self.odin)) != nil)
    }

    @Test func aRedirectIsNotFollowed() async throws {
        let calls = TraceCalls()
        let url = try #require(URL(string: Self.odin))
        let answer = try #require(
            HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        let task = URLSession.shared.dataTask(with: url)
        #expect(
            await calls.urlSession(
                .shared, task: task, willPerformHTTPRedirection: answer,
                newRequest: URLRequest(url: url)) == nil)
        task.cancel()
    }
}
