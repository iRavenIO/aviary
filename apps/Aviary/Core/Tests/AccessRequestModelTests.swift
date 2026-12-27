import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The access request queue: oldest first, one at a time, answered
/// through the client, asked every second only while a run is active.
@MainActor
struct AccessRequestModelTests {
    final class FakeClient: AccessRequestsClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _lists: [[AccessRequest]] = []
        private var _answers: [(String, String, AccessAnswer)] = []
        private var _asks = 0
        var failAnswer: Error?

        func queue(_ list: [AccessRequest]) {
            lock.lock()
            defer { lock.unlock() }
            _lists.append(list)
        }
        var answers: [(String, String, AccessAnswer)] {
            lock.lock()
            defer { lock.unlock() }
            return _answers
        }
        var asks: Int {
            lock.lock()
            defer { lock.unlock() }
            return _asks
        }

        func accessRequests(runId: String?) async throws -> [AccessRequest] {
            lock.withLock {
                _asks += 1
                return _lists.count > 1 ? _lists.removeFirst() : (_lists.first ?? [])
            }
        }

        func answerAccessRequest(runId: String, id: String, answer: AccessAnswer) async throws
            -> AccessRequest
        {
            if let failAnswer { throw failAnswer }
            lock.withLock { _answers.append((runId, id, answer)) }
            return AccessRequestModelTests.request(id, raised: 0)
        }
    }

    nonisolated static func request(_ id: String, raised: Int64, reason: String? = nil)
        -> AccessRequest
    {
        AccessRequest(
            id: id, runId: "r-1", kind: .host, target: "example.com", reason: reason,
            source: .gateway, raisedAt: EpochMicroseconds(raised))
    }

    @Test func oldestFirstAndCountText() async {
        let client = FakeClient()
        client.queue([
            Self.request("b", raised: 20), Self.request("a", raised: 10),
            Self.request("c", raised: 30),
        ])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        #expect(model.current?.id == "a")
        #expect(model.countText == "1 of 3")
        #expect(model.hasOpen)
    }

    @Test func oneRequestHasNoCount() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        #expect(model.countText == nil)
    }

    @Test func answerCallsTheClientAndDropsTheRequest() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1), Self.request("b", raised: 2)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.session)
        #expect(client.answers.count == 1)
        #expect(client.answers.first?.1 == "a" && client.answers.first?.2 == .session)
        #expect(model.current?.id == "b")
    }

    /// Security negative test: the button of an answered request sends nothing more, whatever it
    /// asks for, and never answers the request that comes next.
    @Test func aSecondPressDoesNotAnswerTheNextRequest() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1), Self.request("b", raised: 2)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        // Two presses before either is sent, as from two tasks of one button.
        async let first: Void = model.answer(.once, id: "a")
        async let second: Void = model.answer(.project, id: "a")
        _ = await (first, second)
        await model.answer(.session, id: "a")
        #expect(client.answers.count == 1)
        #expect(client.answers.first?.1 == "a")
        #expect(model.current?.id == "b")
    }

    /// Security negative test: `project` is never sent for a root request; the
    /// request stays and a valid answer still goes.
    @Test func aRootRequestIsNeverAnsweredProject() async {
        let client = FakeClient()
        let root = AccessRequest(
            id: "r", runId: "r-1", kind: .root, target: AccessRequest.rootTarget,
            reason: "apt-get install -y jq", source: .agent, raisedAt: 1)
        client.queue([root])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.project)
        #expect(client.answers.isEmpty)
        #expect(model.current?.id == "r")
        #expect(model.errorText != nil)
        await model.answer(.once)
        #expect(client.answers.first?.2 == .once)
    }

    /// Security negative test: a cut root command is never answered once;
    /// session still goes.
    @Test func aCutRootCommandIsNeverAnsweredOnce() async {
        let client = FakeClient()
        let root = AccessRequest(
            id: "r", runId: "r-1", kind: .root, target: AccessRequest.rootTarget,
            reason: AccessRequest.cleanReason("/bin/echo " + String(repeating: "x", count: 700)),
            source: .agent, raisedAt: 1)
        client.queue([root])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.once)
        #expect(client.answers.isEmpty)
        #expect(model.current?.id == "r")
        await model.answer(.session)
        #expect(client.answers.first?.2 == .session)
    }

    /// Security negative test: `project` is never sent for an ssh request.
    @Test func anSSHRequestIsNeverAnsweredProject() async {
        let client = FakeClient()
        let asked = AccessRequest(
            id: "s", runId: "r-1", kind: .ssh, target: "me@laptop",
            reason: "github.com (SHA256:abc)", source: .agent, raisedAt: 1)
        client.queue([asked])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.project)
        #expect(client.answers.isEmpty)
        #expect(model.errorText == "An SSH key request can't be answered project.")
        #expect(model.current?.id == "s")
    }

    @Test func aFailedAnswerShowsASentenceAndTheNextAskBringsTheRequestBack() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1)])
        client.failAnswer = NSError(domain: "t", code: 1)
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.deny)
        #expect(model.errorText != nil && !model.hasOpen)
        await model.poll()
        #expect(model.current?.id == "a")
    }

    @Test func noRunActiveMeansNoAskingAndAnEmptyQueue() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        model.setActive(false)
        #expect(!model.hasOpen && !model.isPolling)
        #expect(client.asks == 1)
    }

    @Test func askingRepeatsWhileActiveAndStopsAfter() async {
        let client = FakeClient()
        client.queue([Self.request("a", raised: 1)])
        // The pause returns at once three times, then waits until the task is cancelled.
        let pauses = Counter()
        let model = AccessRequestModel(
            client: client,
            sleep: { seconds in
                #expect(seconds == 1)
                if pauses.next() > 3 {
                    while !Task.isCancelled { await Task.yield() }
                }
            })
        model.setActive(true)
        for _ in 0..<2000 where client.asks < 4 { await Task.yield() }
        #expect(client.asks >= 4)
        model.setActive(false)
        #expect(!model.isPolling)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            n += 1
            return n
        }
    }

    @Test func noClientShowsNothing() async {
        let model = AccessRequestModel(client: nil, sleep: { _ in })
        model.setActive(true)
        await model.poll()
        await model.answer(.deny)
        #expect(!model.hasOpen && !model.isPolling)
    }
}
