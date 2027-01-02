import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryTrace

private let first = RunID(rawValue: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV")!
private let second = RunID(rawValue: "run_01ARZ3NDEKTSV4RRFFQ69G5FAW")!
private let odin = "https://odin.example.com"

/// A log in memory that is its own queue, and a server that keeps what it gets.
private final class Stand: TraceStore, Sendable {
    struct State {
        var marks: [TraceMark] = []
        var sources: [RunID: TraceSource] = [:]
        var events: [RunID: [Event]] = [:]
        var setting = TraceSetting(level: .facts, address: odin)
        var key: String? = "key-1"
        var requests: [URLRequest] = []
        var products = #"{"saga":{"enabled":true}}"#
        /// The next answers to spans; after them the server takes everything.
        var answers: [TraceAnswer?] = []
        var onPost: (@Sendable (inout State) -> Void)?
    }
    let state = Mutex(State())

    func open() -> [TraceMark] { state.withLock { $0.marks.filter { !$0.finished } } }
    func source(_ run: RunID) -> TraceSource? { state.withLock { $0.sources[run] } }
    func events(_ run: RunID, after: Int, limit: Int) -> [Event] {
        state.withLock {
            Array(
                ($0.events[run] ?? []).filter {
                    $0.id > after && TraceSpans.kinds.contains($0.kind)
                }
                .prefix(limit))
        }
    }
    func call(_ run: RunID, tool: String, before: Int) -> Event? {
        state.withLock {
            ($0.events[run] ?? []).last {
                $0.id < before && $0.toolUseId == tool && $0.status == .running
            }
        }
    }
    func save(_ mark: TraceMark) {
        state.withLock { s in
            guard let at = s.marks.firstIndex(where: { $0.run == mark.run }) else { return }
            s.marks[at] = mark
        }
    }

    func add(_ run: RunID, _ events: [Event], ended: Bool = true, level: TraceLevel = .facts) {
        state.withLock {
            $0.marks.append(TraceMark(run: run, level: level, address: odin))
            $0.events[run] = events
            $0.sources[run] = TraceSource(
                run: TraceRun(id: run, agentId: "codex", version: "1"), started: 1,
                ended: ended ? 9 : nil, failed: false, lastEvent: events.last?.id ?? 0)
        }
    }

    func sender(mostWaiting: Int = TraceSender.mostWaiting) -> TraceSender {
        TraceSender(
            store: self, mostWaiting: mostWaiting,
            setting: { self.state.withLock { $0.setting } },
            key: { self.state.withLock { $0.key } },
            call: { request in
                try self.state.withLock { s in
                    s.requests.append(request)
                    if request.httpMethod != "POST" {
                        return TraceAnswer(status: 200, body: Data(s.products.utf8))
                    }
                    s.onPost?(&s)
                    guard !s.answers.isEmpty else { return TraceAnswer(status: 202) }
                    guard let answer = s.answers.removeFirst() else { throw URLError(.timedOut) }
                    return answer
                }
            })
    }

    var posts: [URLRequest] { state.withLock { $0.requests.filter { $0.httpMethod == "POST" } } }

    /// The ids of all spans that the server was sent, in order.
    func spans() throws -> [String] {
        try posts.flatMap { request -> [String] in
            let all = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
            let parts = (all as? [String: Any])?["resourceSpans"] as? [[String: Any]]
            let scopes = parts?.first?["scopeSpans"] as? [[String: Any]]
            return (scopes?.first?["spans"] as? [[String: Any]] ?? []).compactMap {
                $0["spanId"] as? String
            }
        }
    }
}

private func prompts(_ run: RunID, _ count: Int, from: Int = 1) -> [Event] {
    (from..<(from + count)).map {
        Event(
            runId: run, id: $0, ts: Int64($0), kind: .user, source: .hostGateway, trust: .host,
            summary: "PRIVATE", status: .ok)
    }
}

@Suite struct TraceSenderTests {
    @Test func offMakesNoCall() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 3))
        stand.state.withLock { $0.setting.level = .off }
        #expect(try await stand.sender().pass() == .off)
        #expect(stand.state.withLock { $0.requests }.isEmpty)
    }

    @Test func aRunGoesOnceAndItsWholeComesLast() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1000))
        let sender = stand.sender()
        #expect(try await sender.pass() == .upToDate)
        #expect(try await sender.pass() == .upToDate)
        let spans = try stand.spans()
        #expect(spans.count == 1001 && Set(spans).count == 1001)
        #expect(stand.posts.count == 4 && stand.open().isEmpty)
        #expect(
            stand.posts.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer key-1"
            })
        #expect(stand.posts[0].url?.absoluteString == "\(odin)/saga/v1/otlp/v1/traces")
        #expect(
            !stand.posts.contains {
                String(decoding: $0.httpBody!, as: UTF8.self).contains("PRIVATE")
            })
    }

    @Test func aMacThatWasOfflineSendsTheRestOnce() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 900))
        stand.state.withLock { $0.answers = [TraceAnswer(status: 202), nil, nil] }
        #expect(try await stand.sender().pass() == .waiting(seconds: 10))
        // Another start of the daemon goes on at the mark.
        let sender = stand.sender()
        #expect(try await sender.pass() == .waiting(seconds: 10))
        #expect(stand.open()[0].sent == 400)
        #expect(try await sender.pass() == .upToDate)
        #expect(Set(try stand.spans()).count == 901 && stand.open().isEmpty)
        // The part that had no answer went again, with the same ids.
        #expect(try stand.spans().count == 901 + 2 * 400)
    }

    @Test func theServerSaysHowLongToWait() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.answers = [TraceAnswer(status: 429, wait: 77)] }
        #expect(try await stand.sender().pass() == .waiting(seconds: 77))
        #expect(stand.open()[0].sent == 0 && stand.open()[0].dropped == 0)
    }

    @Test(arguments: [401, 403]) func aKeyWithoutTheRightStopsIt(_ status: Int) async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.answers = [TraceAnswer(status: status)] }
        #expect(try await stand.sender().pass() == .refused)
        #expect(stand.posts.count == 1 && stand.open()[0].sent == 0)
    }

    @Test(arguments: [#"{"saga":{"enabled":false}}"#, #"{"forseti":{"enabled":true}}"#, "[]"])
    func aServerWithoutATraceStoreGetsNothing(_ products: String) async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.products = products }
        #expect(try await stand.sender().pass() != .upToDate)
        #expect(stand.posts.isEmpty)
        #expect(
            stand.state.withLock { $0.requests }.allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == nil
            })
    }

    @Test func oneSpanThatTheServerRefusesDoesNotHoldTheOthers() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 2), ended: false)
        let no = TraceAnswer(status: 400)
        stand.state.withLock { $0.answers = [no, no] }
        #expect(try await stand.sender().pass() == .upToDate)
        #expect(stand.open()[0].sent == 2 && stand.open()[0].dropped == 1)
    }

    @Test func aPartlyTakenRequestIsCounted() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 3), ended: false)
        let body = Data(#"{"partialSuccess":{"rejectedSpans":"2"}}"#.utf8)
        stand.state.withLock { $0.answers = [TraceAnswer(status: 202, body: body)] }
        #expect(try await stand.sender().pass() == .upToDate)
        #expect(stand.open()[0].dropped == 2 && stand.posts.count == 1)
    }

    @Test func theOldestIsLeftOutWhenTooMuchWaits() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 10), ended: false)
        stand.add(second, prompts(second, 10), ended: false)
        #expect(try await stand.sender(mostWaiting: 12).pass() == .upToDate)
        #expect(stand.open().map(\.dropped) == [8, 0])
        #expect(try stand.spans().count == 12)
    }

    @Test func switchingOffIsHeardBetweenTwoRequests() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 900))
        stand.state.withLock { $0.onPost = { $0.setting.level = .off } }
        _ = try await stand.sender().pass()
        #expect(stand.posts.count == 1 && stand.open()[0].sent == 400)
    }

    @Test func anotherServerDoesNotGetWhatWasMeantForTheFirst() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.setting.address = "https://other.example.com" }
        #expect(try await stand.sender().pass() == .upToDate)
        #expect(stand.state.withLock { $0.requests }.isEmpty)
    }

    /// A run made at `facts` stays there, and a run made at `content` follows the setting down.
    @Test func textGoesOnlyWhenBothSayIt() async throws {
        for (made, now, text) in [
            (TraceLevel.facts, TraceLevel.content, false), (.content, .facts, false),
            (.content, .content, true),
        ] {
            let stand = Stand()
            stand.add(first, prompts(first, 1), ended: false, level: made)
            stand.state.withLock { $0.setting.level = now }
            _ = try await stand.sender().pass()
            let body = String(decoding: stand.posts[0].httpBody ?? Data(), as: UTF8.self)
            #expect(body.contains("PRIVATE") == text)
        }
    }

    @Test func aResultFindsItsCallFromBefore() async throws {
        let stand = Stand()
        func tool(_ id: Int, _ phase: String, _ status: EventStatus) -> Event {
            Event(
                runId: first, id: id, ts: Int64(id) * 1000, kind: .tool, source: .hostGateway,
                trust: .host, toolUseId: "t", summary: "", status: status,
                attrs: .object(["phase": .string(phase), "tool": .string("Bash")]))
        }
        stand.add(
            first,
            [tool(1, "call", .running)] + prompts(first, 400, from: 2) + [tool(402, "result", .ok)],
            ended: false)
        #expect(try await stand.sender().pass() == .upToDate)
        let last = String(decoding: stand.posts.last?.httpBody ?? Data(), as: UTF8.self)
        #expect(last.contains("\"startTimeUnixNano\":\"1000000\"") && last.contains("Bash"))
    }

    @Test func aRunThatWasDeletedEnds() async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.sources = [:] }
        #expect(try await stand.sender().pass() == .upToDate)
        #expect(stand.open().isEmpty && stand.posts.isEmpty)
    }

    @Test(arguments: [
        "http://odin.example.com", "https://a@odin.example.com", "https://odin.example.com/x",
        "https://odin.example.com?k=1", "odin.example.com", "",
    ]) func aKeyGoesOnlyToAPlainHTTPSAddress(_ address: String) async throws {
        let stand = Stand()
        stand.add(first, prompts(first, 1))
        stand.state.withLock { $0.setting.address = address }
        #expect(try await stand.sender().pass() == .badAddress)
        #expect(stand.state.withLock { $0.requests }.isEmpty)
    }
}
