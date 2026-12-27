import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The "Tools given to the agent" model.
@MainActor @Suite struct RunToolsModelTests {
    private final class Fake: RunToolsClient, @unchecked Sendable {
        var servers: [McpServerRow] = [
            McpServerRow(name: "github", source: .project, transport: .stdio, way: nil),
            McpServerRow(name: "notion", source: .claudeUser, transport: .http, way: .connect),
            McpServerRow(name: "idle", source: .claudeUser, transport: .stdio, way: .off),
        ]
        var saved: [String] = []
        var failSave = false
        var failStop = false
        var failResume = false
        var stopDelay: Duration = .zero
        var saveDelay: Duration = .zero
        var saves: [[String]] = []
        var calls: [String] = []

        func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply {
            McpServersReply(servers: servers)
        }

        func runTools(_ request: RunToolsRequest) async throws -> RunToolsReply {
            if let names = request.disabledMcp {
                try await Task.sleep(for: saveDelay)
                saves.append(names)
                if failSave { throw AviaryError(.invalidState, message: "no") }
                saved = names
            }
            return RunToolsReply(disabledMcp: saved)
        }

        func stopRunAndWait(_ runId: String) async throws -> RunSummary {
            calls.append("stop")
            try await Task.sleep(for: stopDelay)
            if failStop { throw AviaryError(.invalidState, message: "no") }
            return RunSummary(
                id: runId, projectId: "p", agentId: "claude-code", state: .interrupted,
                cwd: "/w", profile: "default")
        }

        func resumeRun(_ run: RunSummary) async throws -> String {
            calls.append("resume")
            if failResume { throw AviaryError(.invalidState, message: "no") }
            return "run_NEW"
        }
    }

    private static let id = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func model(_ fake: Fake, active: Bool = true) -> RunToolsModel {
        RunToolsModel(runId: Self.id, projectRoot: "/w", runActive: active, client: fake)
    }

    @Test func rowsNameTheOriginAndWhatCanBeSwitched() {
        let rows = ToolsListing.rows(servers: Fake().servers, inRun: ["github", "vm-own"])
        #expect(rows.map(\.name) == ["github", "notion", "idle", "vm-own"])
        #expect(rows.map(\.origin) == [.project, .mac, .mac, .run])
        #expect(rows.map(\.switchable) == [true, true, false, false])
        #expect(rows[2].note == RunToolsText.macOff)
        #expect(rows[3].note == RunToolsText.runOwn)
    }

    @Test func aSwitchSavesTheChoiceAndWaitsForARestart() async {
        let fake = Fake()
        let model = model(fake)
        await model.load()
        #expect(model.phase == .loaded)
        await model.set("github", on: false)
        #expect(fake.saved == ["github"])
        #expect(!model.isOn("github"))
        #expect(model.pendingRestart)
        await model.set("github", on: true)
        #expect(fake.saved == [])
        #expect(model.isOn("github"))
    }

    @Test func aRefusedSaveLeavesTheSwitchWhereItWas() async {
        let fake = Fake()
        fake.failSave = true
        let model = model(fake)
        await model.load()
        await model.set("github", on: false)
        #expect(model.isOn("github"))
        #expect(!model.pendingRestart)
        #expect(model.message == RunToolsText.saveFailed)
    }

    @Test func anEndedRunChangesNothing() async {
        let fake = Fake()
        let model = model(fake, active: false)
        await model.load()
        await model.set("github", on: false)
        #expect(fake.saved == [])
        #expect(model.isOn("github"))
        await model.restart()
        #expect(fake.calls.isEmpty)
    }

    @Test func restartStopsThenResumes() async {
        let fake = Fake()
        let model = model(fake)
        await model.load()
        await model.set("github", on: false)
        await model.restart()
        #expect(fake.calls == ["stop", "resume"])
        #expect(model.restartedAs == "run_NEW")
        #expect(!model.pendingRestart)
    }

    @Test func aFailedStopDoesNotResume() async {
        let fake = Fake()
        fake.failStop = true
        let model = model(fake)
        await model.load()
        await model.restart()
        #expect(fake.calls == ["stop"])
        #expect(model.restartedAs == nil)
        #expect(model.message == RunToolsText.restartFailed)
    }

    @Test func aSlowStopIsWaitedFor() async {
        let fake = Fake()
        fake.stopDelay = .milliseconds(300)
        let model = model(fake)
        await model.load()
        await model.restart()
        #expect(fake.calls == ["stop", "resume"])
        #expect(model.restartedAs == "run_NEW")
        // The client waits for the real stop: a limit far above the default 2 seconds.
        #expect(LiveDaemonClient.stopWaitLimit >= 30)
    }

    @Test func theButtonAsksBeforeAnythingStops() async {
        let fake = Fake()
        let model = model(fake)
        await model.load()
        model.requestRestart()
        #expect(model.confirmingRestart)
        #expect(fake.calls.isEmpty)
        await model.restart()
        #expect(!model.confirmingRestart)
        #expect(fake.calls == ["stop", "resume"])
    }

    @Test func aFailedResumeSaysTheAgentIsStopped() async {
        let fake = Fake()
        fake.failResume = true
        let model = model(fake)
        await model.load()
        await model.restart()
        #expect(model.message == RunToolsText.stoppedOnly)
        #expect(model.restartedAs == nil)
        #expect(!model.runActive)
    }

    @Test func theNewRunIsOpenedAfterARestart() async {
        let fake = Fake()
        let model = model(fake)
        var opened: String?
        model.onRestarted = { opened = $0 }
        await model.load()
        await model.restart()
        #expect(opened == "run_NEW")
        #expect(!model.runActive)
    }

    @Test func twoQuickSwitchesBothStay() async {
        let fake = Fake()
        fake.saveDelay = .milliseconds(80)
        let model = model(fake)
        await model.load()
        async let first: Void = model.set("github", on: false)
        async let second: Void = model.set("notion", on: false)
        _ = await (first, second)
        #expect(fake.saved == ["github", "notion"])
        #expect(!model.isOn("github") && !model.isOn("notion"))
        #expect(model.message == nil)
    }

    @Test func aProjectServerHasNoSwitchWithoutAnAllowList() {
        let servers = Fake().servers
        let locked = ToolsListing.rows(servers: servers, inRun: [], projectLimited: false)
        #expect(locked[0].switchable == false)
        #expect(locked[0].note == RunToolsText.projectNeedsAllow)
        #expect(locked[1].switchable == true)
        let open = ToolsListing.rows(servers: servers, inRun: [], projectLimited: true)
        #expect(open[0].switchable == true)
    }
}
