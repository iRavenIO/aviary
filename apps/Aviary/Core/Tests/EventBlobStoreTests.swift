import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A loader that answers from a table, records its calls and can fail for a name.
final class FakeBlobLoader: EventBlobLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var table: [String: (Data, Bool)]
    private var failing: Set<String> = []
    private(set) var calls: [String] = []

    init(_ table: [String: (Data, Bool)]) { self.table = table }

    func fail(_ name: String, _ value: Bool = true) {
        lock.withLock { if value { failing.insert(name) } else { failing.remove(name) } }
    }

    func blob(runId: String, eventId: Int, name: String) async throws -> (data: Data, cut: Bool) {
        let result: (Data, Bool)? = lock.withLock {
            calls.append("\(eventId):\(name)")
            return failing.contains(name) ? nil : table[name]
        }
        guard let result else { throw AviaryError(.internal, message: "No such blob.") }
        return (result.0, result.1)
    }
}

@MainActor @Suite struct EventBlobStoreTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var request: Event {
        Event(
            runId: runId, id: 7, ts: 1_000_000, kind: .net, source: .hostGateway, trust: .host,
            summary: "POST api.test/v1/x", status: .ok,
            attrs: .object(["method": .string("POST")]),
            blobs: .object([
                "requestHeaders": .string("a"), "requestBody": .string("b"),
                "responseHeaders": .string("c"), "responseBody": .string("d"),
            ]))
    }

    private static let table: [String: (Data, Bool)] = [
        "requestHeaders": (Data(#"[["content-type","application/json"]]"#.utf8), false),
        "requestBody": (Data(#"{"a":1}"#.utf8), false),
        "responseHeaders": (Data(#"[["content-type","text/event-stream"]]"#.utf8), false),
        "responseBody": (Data("event: x\ndata: 1\n\n".utf8), true),
    ]

    @Test func onlyTheShownTabLoads() async {
        let loader = FakeBlobLoader(Self.table)
        let store = EventBlobStore(runId: "r", loader: loader)
        let tabs = EventDetail.tabs(for: Self.request)
        await store.load(tabs[0])
        #expect(loader.calls.isEmpty)
        await store.load(tabs[1])
        #expect(loader.calls == ["7:requestHeaders", "7:requestBody"])
        await store.load(tabs[1])
        #expect(loader.calls.count == 2)
        await store.load(tabs[2])
        #expect(loader.calls.count == 4)
        #expect(store.states.count == 4)
    }

    @Test func aFailureIsOneSentenceAndIsTriedAgain() async {
        let loader = FakeBlobLoader(Self.table)
        loader.fail("requestBody")
        let store = EventBlobStore(runId: "r", loader: loader)
        let tab = EventDetail.tabs(for: Self.request)[1]
        await store.load(tab)
        let body = tab.slots[1]
        #expect(store.states[body] == .failed(EventBlobStore.failureText))
        #expect(store.states[tab.slots[0]] != .failed(EventBlobStore.failureText))
        loader.fail("requestBody", false)
        await store.load(tab)
        #expect(store.states[body] == .loaded(Data(#"{"a":1}"#.utf8), cut: false))
        #expect(loader.calls.filter { $0 == "7:requestHeaders" }.count == 1)
    }

    @Test func theDaemonsCutIsKept() async {
        let store = EventBlobStore(runId: "r", loader: FakeBlobLoader(Self.table))
        let tab = EventDetail.tabs(for: Self.request)[2]
        await store.load(tab)
        guard case .loaded(_, let cut)? = store.states[tab.slots[1]] else {
            Issue.record("not loaded")
            return
        }
        #expect(cut)
    }

    @Test func noLoaderLoadsNothingAndPagingForgetsOtherEvents() async {
        let none = EventBlobStore(runId: "r", loader: nil)
        await none.load(EventDetail.tabs(for: Self.request)[1])
        #expect(none.states.isEmpty && !none.canLoad)
        let store = EventBlobStore(runId: "r", loader: FakeBlobLoader(Self.table))
        await store.load(EventDetail.tabs(for: Self.request)[1])
        store.keep(eventId: 8)
        #expect(store.states.isEmpty)
    }

    @Test func badBytesNeverCrash() async {
        let loader = FakeBlobLoader([
            "requestHeaders": (Data(#"{"not":"pairs"}"#.utf8), false),
            "requestBody": (Data([0xFF, 0xFE, 0x00, 0x80]), false),
        ])
        let store = EventBlobStore(runId: "r", loader: loader)
        let tab = EventDetail.tabs(for: Self.request)[1]
        await store.load(tab)
        guard case .loaded(let headers, _)? = store.states[tab.slots[0]],
            case .loaded(let body, _)? = store.states[tab.slots[1]]
        else {
            Issue.record("not loaded")
            return
        }
        #expect(EventDetail.headerRows(headers) == nil)
        #expect(EventDetail.plainText(headers) == #"{"not":"pairs"}"#)
        #expect(EventDetail.renderBody(body, contentType: nil) == .binary(4))
    }

    /// 63 opening brackets, 520,000 zeros, 63 closing brackets: about 1.04 MB.
    private static func hostileJSON() -> Data {
        let open = String(repeating: "[", count: 63)
        let close = String(repeating: "]", count: 63)
        return Data((open + "[" + String(repeating: "0,", count: 519_999) + "0]" + close).utf8)
    }

    @Test func aHostileJSONBodyIsRefusedQuicklyAndShownAsText() async {
        let data = Self.hostileJSON()
        #expect(data.count > 1_000_000)
        let clock = ContinuousClock()
        let started = clock.now
        let render = EventDetail.renderBody(data, contentType: "application/json")
        #expect(clock.now - started < .seconds(60))
        guard case .unformatted(let text) = render else {
            Issue.record("not left unformatted")
            return
        }
        #expect(text.hasPrefix("[[[["))
        // The formatter itself, on input under its cap but with output far over its bound.
        let open = String(repeating: "[", count: 63)
        let shape = Data(
            (open + String(repeating: "0,", count: 20_000) + "0" + String(repeating: "]", count: 63))
                .utf8)
        #expect(shape.count < OrderedJSON.maxInputBytes)
        var budget = OrderedJSON.maxOutputBytes
        let again = clock.now
        #expect(OrderedJSON.format(shape, budget: &budget) == .tooLarge)
        #expect(clock.now - again < .seconds(60))
    }

    @Test func formattingHappensOnceWhenTheBlobArrivesNotWhenItIsDrawn() async {
        let body = Data(#"{"a":[1,2,3],"b":{"c":null}}"#.utf8)
        let headers = Data(#"[["content-type","application/json"]]"#.utf8)
        let loader = FakeBlobLoader([
            "requestBody": (body, false), "requestHeaders": (headers, false),
        ])
        let store = EventBlobStore(runId: "r", loader: loader)
        let tab = EventDetail.tabs(for: Self.request)[1]
        await store.load(tab)
        #expect(store.madeCount == 2)
        let slot = tab.slots[1]
        guard case .body(.json)? = store.renders[slot] else {
            Issue.record("not made ready")
            return
        }
        // Reading it again, as every redraw does, makes nothing new; loading again neither.
        for _ in 0..<50 { _ = store.renders[slot] }
        await store.load(tab)
        #expect(store.madeCount == 2)
    }

    @Test func aHostileBlobThroughTheStoreIsMadeReadyOffTheMainThread() async {
        let loader = FakeBlobLoader([
            "requestBody": (Self.hostileJSON(), false),
            "requestHeaders": (Data("[]".utf8), false),
        ])
        let store = EventBlobStore(runId: "r", loader: loader)
        let tab = EventDetail.tabs(for: Self.request)[1]
        await store.load(tab)
        guard case .body(.unformatted)? = store.renders[tab.slots[1]] else {
            Issue.record("not unformatted")
            return
        }
    }

    @Test func jsonLooksRightOnlyWhenItOpensAValue() {
        #expect(OrderedJSON.looksLikeJSON(Data("  {\"a\":1}".utf8)))
        #expect(OrderedJSON.looksLikeJSON(Data("[1]".utf8)))
        #expect(!OrderedJSON.looksLikeJSON(Data("hello".utf8)))
        #expect(!OrderedJSON.looksLikeJSON(Data()))
    }

    @Test func bidiCharactersInABodyAreShownAsEscapes() {
        let json = Data("{\"k\":\"a\u{202E}b\"}".utf8)
        guard case .json(let text) = EventDetail.renderBody(json, contentType: nil) else {
            Issue.record("not json")
            return
        }
        #expect(text.contains("<U+202E>") && !text.contains("\u{202E}"))
    }

    /// The window sets the shown tab right after it opens, which cancels the first load and
    /// starts a second one. The slot must still end loaded.
    @Test func aCancelledLoadStillFinishes() async {
        let loader = FakeBlobLoader(["a": (Data("x: 1".utf8), false)])
        let store = EventBlobStore(runId: Self.runId.rawValue, loader: loader)
        let tab = DetailTab(
            title: "Request",
            parts: [.blob(title: nil, BlobSlot(eventId: 7, name: "a", kind: .headers))])
        let first = Task { await store.load(tab) }
        first.cancel()
        await store.load(tab)
        await first.value
        let slot = tab.slots[0]
        guard case .loaded = store.states[slot] else {
            Issue.record("the slot is \(String(describing: store.states[slot]))")
            return
        }
        #expect(loader.calls == ["7:a"])
    }
}
