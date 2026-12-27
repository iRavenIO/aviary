import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A fake daemon for the Containers tab: a list, logs by id, and a record of every call.
final class FakeContainersClient: RunContainersClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ContainerRow] = []
    private var _supported = true
    private var _logs: [String: [ContainerLogReply]] = [:]
    private var _listCalls = 0
    private var _logRequests: [ContainerLogRequest] = []
    private var _actions: [ContainerActionRequest] = []
    private var _failActions = false

    var rows: [ContainerRow] {
        get { lock.withLock { _rows } }
        set { lock.withLock { _rows = newValue } }
    }
    var supported: Bool {
        get { lock.withLock { _supported } }
        set { lock.withLock { _supported = newValue } }
    }
    var failActions: Bool {
        get { lock.withLock { _failActions } }
        set { lock.withLock { _failActions = newValue } }
    }
    var listCalls: Int { lock.withLock { _listCalls } }
    var logRequests: [ContainerLogRequest] { lock.withLock { _logRequests } }
    var actions: [ContainerActionRequest] { lock.withLock { _actions } }

    /// Queues log replies for a container, returned in order; then an empty one.
    func queueLog(_ id: String, _ text: String, next: Int, missed: Bool = false) {
        lock.withLock {
            _logs[id, default: []].append(
                ContainerLogReply(
                    runId: "r1", id: id, supported: _supported, data: Data(text.utf8), next: next,
                    missed: missed))
        }
    }

    func containers(_ request: ContainersRequest) async throws -> ContainersReply {
        lock.withLock {
            _listCalls += 1
            return ContainersReply(
                runId: request.runId, supported: _supported, containers: _supported ? _rows : [],
                listedAt: 1)
        }
    }

    func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply {
        lock.withLock {
            _logRequests.append(request)
            if var queue = _logs[request.id], !queue.isEmpty {
                let reply = queue.removeFirst()
                _logs[request.id] = queue
                return reply
            }
            return ContainerLogReply(
                runId: request.runId, id: request.id, supported: _supported, data: Data(),
                next: request.after, missed: false)
        }
    }

    func containerAction(_ request: ContainerActionRequest) async throws -> ContainerActionReply {
        try lock.withLock {
            _actions.append(request)
            if _failActions {
                throw AviaryError(.invalidState, message: "The run is not running.")
            }
            return ContainerActionReply(
                runId: request.runId, id: request.id, action: request.action)
        }
    }
}

enum ContainerFixtures {
    static func row(
        _ id: String, name: String, project: String = "shop", state: ContainerState = .running,
        exitCode: Int = -1, startedAt: Int = 1_000
    ) -> ContainerRow {
        ContainerRow(
            id: id, name: name, image: "docker.io/library/\(name):latest",
            ports: state == .running ? "0.0.0.0:8080->80/tcp" : "", project: project,
            state: state, exitCode: exitCode, startedAt: startedAt)
    }
}

@MainActor @Suite struct RunContainersModelTests {
    private func make(_ client: FakeContainersClient, active: Bool = true) -> RunContainersModel {
        RunContainersModel(client: client, runId: "r1", runActive: active)
    }

    @Test func groupsByProjectWithLooseContainersLast() async {
        let client = FakeContainersClient()
        client.rows = [
            ContainerFixtures.row("c", name: "loose", project: ""),
            ContainerFixtures.row("b", name: "web", project: "shop"),
            ContainerFixtures.row("a", name: "db", project: "shop"),
            ContainerFixtures.row("d", name: "api", project: "blog"),
        ]
        let model = make(client)
        await model.refresh()
        #expect(model.hasLoaded)
        #expect(model.supported == true)
        #expect(model.groups.map(\.project) == ["blog", "shop", ""])
        #expect(model.groups[1].rows.map(\.name) == ["db", "web"])
        #expect(model.groups[2].title == RunContainersText.noProject)
    }

    @Test func olderImageSaysSo() async {
        let client = FakeContainersClient()
        client.supported = false
        let model = make(client)
        await model.refresh()
        #expect(model.supported == false)
        #expect(model.containers.isEmpty)
        #expect(!model.canAct)
        #expect(
            RunContainersText.unsupported
                == "This run's VM image is older than containers support. New runs have it.")
    }

    @Test func logAppendsAndFollowsNext() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        client.queueLog("a", "one\n", next: 4)
        client.queueLog("a", "two\n", next: 8)
        let model = make(client)
        await model.refresh()
        await model.select("a")
        #expect(model.logText == "one\n")
        await model.refresh()
        #expect(model.logText == "one\ntwo\n")
        #expect(client.logRequests.map(\.after) == [0, 4])
    }

    @Test func missedClearsBeforeAdding() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        client.queueLog("a", "old\n", next: 4)
        client.queueLog("a", "new\n", next: 100, missed: true)
        let model = make(client)
        await model.refresh()
        await model.select("a")
        await model.refresh()
        #expect(model.logText == "new\n")
        #expect(model.logMissed)
    }

    @Test func searchKeepsMatchingLines() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        client.queueLog("a", "GET /\nERROR boom\nGET /x\n", next: 30)
        let model = make(client)
        await model.refresh()
        await model.select("a")
        model.searchText = "error"
        #expect(model.shownLog == "ERROR boom")
    }

    @Test func goneContainerClosesItsLog() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        client.queueLog("a", "x\n", next: 2)
        let model = make(client)
        await model.refresh()
        await model.select("a")
        client.rows = []
        await model.refresh()
        #expect(model.selectedId == nil)
        #expect(model.logText.isEmpty)
    }

    @Test func plainTextDropsEscapesAndControls() {
        let raw =
            Data("\u{1B}[31mred\u{1B}[0m\r\n\u{1B}]0;title\u{07}ok\u{08}\tdone".utf8)
            + Data([0xFF])
        #expect(RunContainersModel.plainText(raw) == "red\nok\tdone\u{FFFD}")
    }

    @Test func stopIsSentAtOnceAndNotTwice() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        let model = make(client)
        await model.refresh()
        await model.perform(.stop, on: "a")
        #expect(client.actions == [ContainerActionRequest(runId: "r1", id: "a", action: .stop)])
    }

    @Test func removeAsksFirst() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        let model = make(client)
        await model.refresh()
        await model.perform(.remove, on: "a")
        #expect(client.actions.isEmpty)
        #expect(model.removalAsked?.id == "a")
        model.cancelRemoval()
        #expect(model.removalAsked == nil)
        #expect(client.actions.isEmpty)
        await model.perform(.remove, on: "a")
        await model.confirmRemoval()
        #expect(client.actions.map(\.action) == [.remove])
        #expect(model.removalAsked == nil)
    }

    @Test func noActionOnEndedRunOrUnknownId() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        let ended = make(client, active: false)
        await ended.refresh()
        await ended.perform(.start, on: "a")
        let live = make(client)
        await live.refresh()
        await live.perform(.start, on: "zzz")
        #expect(client.actions.isEmpty)
    }

    @Test func failedActionShowsItsReason() async {
        let client = FakeContainersClient()
        client.rows = [ContainerFixtures.row("a", name: "web")]
        client.failActions = true
        let model = make(client)
        await model.refresh()
        await model.perform(.restart, on: "a")
        #expect(model.actionError == "The run is not running.")
        #expect(model.busy.isEmpty)
    }

    @Test func pollsWhileShownAndStopsWhenHidden() async {
        let client = FakeContainersClient()
        let gate = TickGate()
        let model = RunContainersModel(
            client: client, runId: "r1", runActive: true, sleep: { _ in await gate.wait() })
        model.show()
        #expect(model.isPolling)
        await gate.release()
        await gate.release()
        await eventually { client.listCalls >= 3 }
        model.hide()
        #expect(!model.isPolling)
        let calls = client.listCalls
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(client.listCalls == calls)
    }

    @Test func endedRunReadsOnce() async {
        let client = FakeContainersClient()
        let model = make(client, active: false)
        model.show()
        await eventually { !model.isPolling }
        #expect(client.listCalls == 1)
    }

    @Test func stateAndUptimeTexts() {
        let now = Date(timeIntervalSince1970: 1_000 + 3_725)
        #expect(
            RunContainersText.uptime(ContainerFixtures.row("a", name: "web"), now: now)
                == "Up 1 h 2 min")
        let exited = ContainerFixtures.row("b", name: "job", state: .exited, exitCode: 2)
        #expect(RunContainersText.state(exited) == "Exited (2)")
        #expect(RunContainersText.uptime(exited, now: now).isEmpty)
    }
}
