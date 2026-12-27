import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct EventDetailTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, toolUseId: String? = nil, status: EventStatus = .ok,
        summary: String = "s", attrs: [String: RecordJSON] = [:], blobs: [String: RecordJSON]? = nil
    ) -> Event {
        Event(
            runId: runId, id: id, ts: 1_000_000, kind: kind, source: .hostGateway, trust: .host,
            toolUseId: toolUseId, summary: summary, status: status, attrs: .object(attrs),
            blobs: blobs.map { .object($0) })
    }

    private static func titles(_ tabs: [DetailTab]) -> [String] { tabs.map(\.title) }

    @Test func tabsFollowTheKind() {
        #expect(
            Self.titles(EventDetail.tabs(for: Self.event(1, .net)))
                == ["Overview", "Request", "Response"])
        #expect(
            Self.titles(EventDetail.tabs(for: Self.event(1, .blocked)))
                == ["Overview", "Request", "Response"])
        #expect(
            Self.titles(EventDetail.tabs(for: Self.event(1, .tool, toolUseId: "a")))
                == ["Input", "Result", "Details"])
        for kind in [EventKind.user, .assistant, .system] {
            #expect(Self.titles(EventDetail.tabs(for: Self.event(1, kind))) == ["Text", "Details"])
        }
        for kind in [EventKind.lifecycle, .dns, .process, .gap] {
            #expect(Self.titles(EventDetail.tabs(for: Self.event(1, kind))) == ["Details"])
        }
    }

    @Test func overviewUsesReadableLabels() {
        let net = Self.event(
            1, .net,
            attrs: [
                "method": .string("GET"), "host": .string("example.test"),
                "path": .string("/a"), "status": .int(200), "bytesUp": .int(512),
                "bytesDown": .int(2048), "durationMs": .int(250), "ruleId": .string("r1"),
            ])
        guard case .table(_, let rows) = EventDetail.tabs(for: net)[0].parts[0] else {
            Issue.record("no table")
            return
        }
        let keys = rows.map(\.key)
        #expect(keys.starts(with: ["Method", "Host", "Path", "Status", "Decision", "Rule"]))
        #expect(!keys.contains { $0.contains("attrs") })
        #expect(rows.first { $0.key == "Decision" }?.value == "Allowed")
        let blocked = Self.event(2, .blocked, attrs: ["host": .string("evil.test")])
        guard case .table(_, let more) = EventDetail.tabs(for: blocked)[0].parts[0] else { return }
        #expect(more.first { $0.key == "Decision" }?.value == "Blocked")
    }

    @Test func missingBlobsAreNotCaptured() {
        let net = Self.event(1, .net)
        let request = EventDetail.tabs(for: net)[1]
        #expect(
            Array(request.parts.dropFirst())
                == [.notCaptured(title: "Headers"), .notCaptured(title: "Body")])
        #expect(EventDetail.notCapturedText == "Not captured for this request")
    }

    @Test func namedBlobsBecomeSlots() {
        let net = Self.event(
            1, .net, blobs: ["requestHeaders": .string("h1"), "requestBody": .string("b1")])
        let request = EventDetail.tabs(for: net)[1]
        guard case .blob(_, let headers) = request.parts[1],
            case .blob(_, let body) = request.parts[2]
        else {
            Issue.record("no slots")
            return
        }
        #expect(headers.kind == .headers && headers.name == "requestHeaders")
        #expect(body.kind == .body && body.headersName == "requestHeaders")
        #expect(body.cutKey == "requestBodyCut")
    }

    @Test func toolTabsJoinCallAndResult() {
        let call = Self.event(
            1, .tool, toolUseId: "a", status: .running, summary: "Bash {\"x\":1}",
            attrs: ["phase": .string("call"), "input": .string("{\"command\":\"ls\",\"n\":1}")])
        let result = Self.event(
            2, .tool, toolUseId: "a", status: .ok, summary: "file1",
            attrs: ["phase": .string("result")])
        #expect(EventDetail.partner(of: call, in: [call, result])?.id == 2)
        #expect(EventDetail.partner(of: result, in: [call, result])?.id == 1)
        let tabs = EventDetail.tabs(for: call, partner: result)
        #expect(tabs[0].parts == [.json(title: nil, "{\n  \"command\": \"ls\",\n  \"n\": 1\n}")])
        #expect(tabs[1].parts == [.text(title: nil, "file1")])
        #expect(EventDetail.tabs(for: result, partner: call)[0].parts == tabs[0].parts)
        let waiting = EventDetail.tabs(for: call)
        #expect(waiting[1].parts == [.message("No result yet.")])
    }

    @Test func readableKeyLabels() {
        #expect(EventDetail.label(forKey: "toolUseId") == "Tool use id")
        #expect(EventDetail.label(forKey: "bytesUp") == "Sent")
        #expect(EventDetail.label(forKey: "stop_reason") == "Stop reason")
    }

    @Test func orderedJSONKeepsTheOrder() {
        let text = OrderedJSON.pretty(Data(#"{"b":1,"a":[true,null,"x"],"c":{}}"#.utf8))
        let expected =
            "{\n  \"b\": 1,\n  \"a\": [\n    true,\n    null,\n    \"x\"\n  ],\n  \"c\": {}\n}"
        #expect(text == expected)
    }

    @Test func orderedJSONRefusesBadInput() {
        for bad in ["", "{", "{\"a\":}", "[1,]", "tru", "{} x", "nan", "\"a\nb\""] {
            #expect(OrderedJSON.pretty(Data(bad.utf8)) == nil, "\(bad)")
        }
        #expect(OrderedJSON.pretty(Data(repeating: 0x20, count: 1_048_577)) == nil)
        let deep = String(repeating: "[", count: 200) + String(repeating: "]", count: 200)
        #expect(OrderedJSON.pretty(Data(deep.utf8)) == nil)
        #expect(OrderedJSON.pretty(Data([0xFF, 0xFE, 0x00])) == nil)
    }

    @Test func headersBecomeRows() {
        let rows = EventDetail.headerRows(
            Data(
                #"[["Content-Type","application/json; charset=utf-8"],["x-api-key","[redacted]"]]"#
                    .utf8))
        #expect(rows?.map(\.key) == ["Content-Type", "x-api-key"])
        #expect(rows.flatMap(EventDetail.contentType(in:)) == "application/json")
        #expect(EventDetail.headerRows(Data("{}".utf8)) == nil)
        #expect(EventDetail.headerRows(Data(#"[["a"]]"#.utf8)) == nil)
    }

    @Test func bodiesAreJSONOrText() {
        #expect(
            EventDetail.renderBody(Data(#"{"a":1}"#.utf8), contentType: "application/json")
                == .json("{\n  \"a\": 1\n}"))
        #expect(
            EventDetail.renderBody(Data("hello\nworld".utf8), contentType: "text/plain")
                == .text("hello\nworld"))
        #expect(EventDetail.renderBody(Data("{\"a\":1}".utf8), contentType: nil) != .text(""))
        // Control and bidirectional characters are made visible.
        #expect(
            EventDetail.renderBody(Data("a\u{202E}b".utf8), contentType: nil)
                == .text("a<U+202E>b"))
    }

    @Test func eventStreamsAreListedEventByEvent() {
        let stream =
            ": ping\nevent: message_start\ndata: {\"a\":1}\n\nevent: note\ndata: hello\ndata: world\n\n"
            + "data: [DONE]\r\n\r\nevent: empty\n\n"
        let render = EventDetail.renderBody(Data(stream.utf8), contentType: "text/event-stream")
        guard case .events(let events, let omitted) = render else {
            Issue.record("not events")
            return
        }
        #expect(omitted == 0)
        #expect(events.map(\.name) == ["message_start", "note", nil])
        #expect(events[0].data == .json("{\n  \"a\": 1\n}"))
        #expect(events[1].data == .text("hello\nworld"))
        #expect(events[2].data == .text("[DONE]"))
    }

    @Test func longStreamsAreBounded() {
        let stream = String(repeating: "data: 1\n\n", count: EventDetail.maxStreamEvents + 7)
        guard
            case .events(let events, let omitted) = EventDetail.renderBody(
                Data(stream.utf8), contentType: "text/event-stream")
        else {
            Issue.record("not events")
            return
        }
        #expect(events.count == EventDetail.maxStreamEvents && omitted == 7)
    }

    @Test func binaryBytesGiveOnlyTheirCount() {
        #expect(EventDetail.renderBody(Data([0xFF, 0xFE, 0x41]), contentType: nil) == .binary(3))
        #expect(EventDetail.renderBody(Data([0x41, 0x00, 0x42]), contentType: nil) == .binary(3))
        #expect(EventDetail.plainText(Data([0xFF])) == "Binary, 1 byte")
        #expect(EventDetail.binaryText(12) == "Binary, 12 bytes")
    }

    @Test func aBodyOfOneMiBIsShownAndMoreIsCut() {
        let exact = Data(repeating: 0x61, count: EventDetail.maxBytes)
        guard case .text(let text) = EventDetail.renderBody(exact, contentType: "text/plain") else {
            Issue.record("not text")
            return
        }
        #expect(text.utf8.count == EventDetail.maxBytes)
        let more = Data(repeating: 0x61, count: EventDetail.maxBytes + 10)
        guard case .text(let cut) = EventDetail.renderBody(more, contentType: nil) else {
            Issue.record("not text")
            return
        }
        #expect(cut.utf8.count == EventDetail.maxBytes)
        // A cut inside a two-byte character does not turn the text into binary.
        var split = Data(repeating: 0x61, count: EventDetail.maxBytes - 1)
        split.append(contentsOf: [0xC3, 0xA9, 0x61])
        if case .binary = EventDetail.renderBody(split, contentType: nil) {
            Issue.record("a cut character made the text binary")
        }
    }

    @Test func cutNotes() {
        #expect(EventDetail.cutNote(dataCount: 10, daemonCut: false, capturedCut: false) == nil)
        #expect(
            EventDetail.cutNote(dataCount: 10, daemonCut: false, capturedCut: true) == "Cut at 1 MB"
        )
        #expect(
            EventDetail.cutNote(
                dataCount: EventDetail.maxBytes + 1, daemonCut: false, capturedCut: false)
                == "Cut at 1 MB")
        #expect(
            EventDetail.cutNote(dataCount: 500, daemonCut: true, capturedCut: false)
                == "Cut at 500 B")
    }

    @Test func requestAndResponseTabsStartWithTheirLine() {
        let net = Self.event(
            1, .net,
            attrs: [
                "method": .string("POST"), "host": .string("api.test"), "path": .string("/v1/x"),
                "status": .int(201), "requestBodyCut": .int(1),
            ],
            blobs: ["requestBody": .string("b"), "responseBody": .string("c")])
        let tabs = EventDetail.tabs(for: net)
        #expect(tabs[1].parts[0] == .text(title: "Request line", "POST api.test/v1/x"))
        #expect(tabs[2].parts[0] == .text(title: "Status", "201"))
        #expect(tabs[1].slots.first?.isCut == true)
        #expect(tabs[2].slots.first?.isCut == false)
    }

    @Test func slotsPutHeadersFirst() {
        let net = Self.event(
            1, .net,
            blobs: ["requestHeaders": .string("h"), "requestBody": .string("b")])
        #expect(EventDetail.tabs(for: net)[1].slots.map(\.kind) == [.headers, .body])
        #expect(EventDetail.tabs(for: net)[0].slots.isEmpty)
    }

    @Test func toolInputAndTextTabsNameTheTextBlob() {
        let call = Self.event(1, .tool, toolUseId: "a", blobs: ["text": .string("t")])
        let tabs = EventDetail.tabs(for: call)
        #expect(tabs[0].slots.map(\.kind) == [.input])
        #expect(tabs[1].slots.isEmpty)
        let prompt = Self.event(2, .user, blobs: ["text": .string("t")])
        #expect(EventDetail.tabs(for: prompt)[0].slots.map(\.kind) == [.text])
        let plain = Self.event(3, .assistant, summary: "short")
        #expect(EventDetail.tabs(for: plain)[0].slots.isEmpty)
        #expect(EventDetail.tabs(for: plain)[0].parts == [.text(title: nil, "short")])
    }
}
