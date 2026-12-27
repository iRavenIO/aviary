import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Faults of runs that stay on, one test for
/// each.
@Suite struct RunKeptReviewTests {
    typealias R = RunRestartTests
    typealias C = RunComebackTests

    /// A world whose waits between tries return at once; `at` runs at each of them.
    static func world(
        rule: String = "after-restart", now: (@Sendable () -> EpochMicroseconds)? = nil,
        waits: C.Waits = C.Waits(), at: (@Sendable (World, Int) -> Void)? = nil
    ) -> World {
        let box = Mutex<WeakWorld?>(nil)
        let w = World(
            persist: ["~/.claude"], stateTransfer: .seconds(9),
            sleep: { time in
                let seconds = Int(time.components.seconds)
                if C.Waits.known.contains(seconds), time == .seconds(seconds),
                    let w = box.withLock({ $0?.world })
                {
                    at?(w, seconds)
                }
                try await waits.sleep(time)
            }, resumeArgs: ["--resume", "{session}"], continueArgs: ["--continue"],
            now: now ?? { 1_000_000_000_000 })
        box.withLock { $0 = WeakWorld(world: w) }
        var config = R.config
        config.restartRule = rule
        w.config.set(config)
        return w
    }

    private final class WeakWorld: Sendable {
        let read: @Sendable () -> World?
        var world: World? { read() }
        init(world: World) {
            weak let held = world
            read = { held }
        }
    }

    /// The agent's saved state holds a conversation.
    static func savesState(_ w: World) {
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
    }

    // MARK: 1. The project folder after a restart of the Mac

    @Test func anotherDeviceNumberIsTheSameFolder() async throws {
        let w = R.world()
        try R.leave(w, try await R.template(w), vm: 901)
        w.volume.device.withLock { $0 = 2 }
        try await R.boot(w)
        #expect(R.live(w).count == 1)
        try await R.end(w)
    }

    @Test(arguments: ["another", "none now", "none then"])
    func anotherVolumeOrOneWithoutAUUIDIsRefused(_ now: String) async throws {
        let w = R.world()
        if now == "none then" { w.volume.uuid.withLock { $0 = nil } }
        let old = try R.leave(w, try await R.template(w), vm: 901)
        w.volume.uuid.withLock {
            $0 = now == "none now" ? nil : "5A1B0000-0000-0000-0000-000000000002"
        }
        try await R.boot(w)
        #expect(R.live(w).isEmpty)
        let said = await R.notes(w, old.id)
        #expect(said.contains(now == "another" ? "is not the one the run had" : "has no UUID"))
    }

    // MARK: 2. What the configuration does not say

    private static let fold = RunMcpAllowTests.context

    /// Starts a run with `before` as the Mac's MCP servers and brings it back with `after`.
    private func servers(
        _ before: String, _ after: String, ways: [String: McpWay]
    ) async throws -> (plan: RunNetworkPlan, notes: String) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-kept-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("claude.json")
        func write(_ servers: String) throws {
            try Data("{\"mcpServers\": {\(servers)}}".utf8).write(to: file)
        }
        try write(before)
        let gateways = RunHostMcpStartTests.RecordingGateways()
        let w = World(
            persist: ["~/.claude"], gateways: gateways, continueArgs: ["--continue"],
            context: Self.fold, mcpFolder: folder.path,
            hostMcpRead: {
                HostMcpReader.read(
                    claudeUserFile: file.path,
                    codexFile: folder.appendingPathComponent("none").path)
            })
        var config = R.config
        var network = ConfigRun.Network()
        network.mode = .agentMcp
        config.network = network
        config.networkMode = .agentMcp
        config.mcpWays = ways
        w.config.set(config)
        let template = try await R.template(w)
        try R.leave(w, template, vm: 901)
        try write(after)
        try await R.boot(w)
        let new = try #require(R.live(w).first)
        let notes = await R.notes(w, new.id)
        try await R.end(w)
        return (try #require(gateways.plans.withLock { $0.last }), notes)
    }

    @Test func anMcpServerThatMovedToAnotherPortIsLeftOut() async throws {
        func db(_ port: Int) -> String {
            "\"db\": {\"type\": \"http\", \"url\": \"http://127.0.0.1:\(port)/mcp\"}"
        }
        let moved = try await servers(db(7001), db(5432), ways: ["db": .connect])
        #expect(moved.plan.modeRules.mcp.loopbackPorts.isEmpty && moved.notes.contains("db"))
        let same = try await servers(db(7001), db(7001), ways: ["db": .connect])
        #expect(same.plan.modeRules.mcp.loopbackPorts == [7001])
        #expect(!same.notes.contains("left out"))
    }

    @Test func aCopiedMcpServerWithAnotherHostOrVariableIsLeftOut() async throws {
        func remote(_ host: String, _ headers: String = "") -> String {
            "\"remote\": {\"type\": \"http\", \"url\": \"https://\(host)/mcp\"\(headers)}"
        }
        let ways: [String: McpWay] = ["remote": .copy]
        let moved = try await servers(remote("a.example"), remote("b.example"), ways: ways)
        #expect(!moved.plan.rules.contains { $0.host == "b.example" })
        #expect(moved.notes.contains("remote"))
        let header = ", \"headers\": {\"Authorization\": \"Bearer FIXTURE\"}"
        let signed = try await servers(
            remote("a.example"), remote("a.example", header), ways: ways)
        #expect(signed.plan.mcpCredentials.list.isEmpty && signed.notes.contains("remote"))
        let same = try await servers(
            remote("a.example", header), remote("a.example", header), ways: ways)
        #expect(same.plan.mcpCredentials.list.map(\.slot) == ["mcp-remote"])

        func tool(_ keys: [String]) -> String {
            let env = keys.map { "\"\($0)\": \"v\"" }.joined(separator: ", ")
            return "\"tool\": {\"command\": \"x\", \"env\": {\(env)}}"
        }
        let copied: [String: McpWay] = ["tool": .copy]
        #expect(
            try await servers(tool(["A"]), tool(["A", "B"]), ways: copied).notes
                .contains("tool is left out"))
        #expect(
            try await !servers(tool(["A"]), tool(["A"]), ways: copied).notes
                .contains("left out"))
    }

    @Test func aNewRuleOfTheAgentIsLeftOutAndALostSignInIsRefused() async throws {
        let api = GatewayRule(id: "claude", host: "api.example", port: 443, methods: ["POST"])
        let gateways = RunHostMcpStartTests.RecordingGateways()
        let w = World(
            persist: ["~/.claude"], gateways: gateways, continueArgs: ["--continue"])
        w.config.set(R.config)
        w.agentRules.list.withLock { $0 = [api] }
        try R.leave(w, try await R.template(w), vm: 901)
        w.agentRules.list.withLock { $0 = [api, GatewayRule(id: "new", host: "new.example")] }
        try await R.boot(w)
        let new = try #require(R.live(w).first)
        #expect(gateways.plans.withLock { $0.last }?.rules.map(\.host) == ["api.example"])
        #expect(await R.notes(w, new.id).contains("new.example"))
        try await R.end(w)

        // The rule that carries the sign-in got more open: it cannot be left out by itself.
        var signIn = api
        signIn.credential = "anthropic"
        let access = try #require(KeptRunAccess(Self.record(rules: [signIn])))
        var wider = signIn
        wider.methods = ["POST", "DELETE"]
        #expect(throws: AviaryError.self) { try access.hold(agentRules: [wider]) }
        var narrower = signIn
        narrower.paths = ["/v1/messages"]
        #expect(try access.hold(agentRules: [narrower]).rules == [narrower])
        // A new way to sign in, beside the old one, is only left out.
        var other = wider
        other.credential = "oauth"
        #expect(try access.hold(agentRules: [signIn, other]).rules == [signIn])
        #expect(throws: AviaryError.self) { try access.check(slots: ["oauth"], person: []) }
        try access.check(
            slots: ["anthropic", "mine"], person: [.object(["credential": .string("mine")])])
    }

    private static func record(rules: [GatewayRule]) -> RecordJSON {
        let stored = rules.map(KeptRunAccess.Rule.init)
        let data = (try? JSONEncoder().encode(stored)) ?? Data()
        return .object([
            "ports": .array([]), "mcpRules": .array([]), "programs": .object([:]),
            "agentRules": (try? JSONDecoder().decode(RecordJSON.self, from: data)) ?? .null,
            "slots": .array(rules.compactMap(\.credential).map(RecordJSON.string)),
        ])
    }

    /// A row that does not say what the run could reach: the run stays ended.
    @Test func aRunWithoutThatRecordIsRefused() async throws {
        let w = R.world()
        try R.leave(w, try await R.template(w), vm: 901) { run in
            guard case .object(var stats)? = run.stats, case .object(var start)? = stats["start"]
            else { return }
            start["access"] = nil
            stats["start"] = .object(start)
            run.stats = .object(stats)
        }
        try await R.boot(w)
        #expect(R.live(w).isEmpty)
    }

    // MARK: 3. Stop and Delete of the old run

    enum Moment: CaseIterable { case beforeTheMove, afterTheMove, running }

    @Test(arguments: Moment.allCases, [true, false])
    func aStopOrADeleteOfTheOldRunEndsTheNewOne(_ at: Moment, _ stops: Bool) async throws {
        let w = R.world()
        let old = try R.leave(w, try await R.template(w), vm: 901)
        try await w.coordinator.recover()
        let act = { @Sendable [coordinator = w.coordinator, records = w.records] in
            if stops {
                try? await coordinator.stop(old.id)
            } else {
                await coordinator.willDelete(old.id)
                records.forget(old.id)
                await coordinator.runDeleted(old.id)
            }
        }
        let acted = Mutex<Task<Void, Never>?>(nil)
        switch at {
        case .beforeTheMove:
            w.records.beforeMove.withLock { hook in
                hook = { _, _ in
                    guard acted.withLock({ $0 }) == nil else { return }
                    let task = Task { await act() }
                    acted.withLock { $0 = task }
                    for _ in 0..<1000 where w.records.run(old.id)?.keepRunning == true {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            await w.coordinator.restartKept()
        case .afterTheMove:
            w.vms.waitForMemory.withLock { $0 = true }
            await w.coordinator.restartKept()
            try await R.until { w.vms.takeOvers.withLock { $0.count } == 2 }
            let task = Task { await act() }
            acted.withLock { $0 = task }
            try await R.until { !w.records.runs.contains(where: \.keepRunning) }
            w.vms.waitForMemory.withLock { $0 = false }
        case .running:
            await w.coordinator.restartKept()
            await w.coordinator.restartsEnded()
            #expect(R.live(w).count == 1)
            await act()
        }
        await w.coordinator.restartsEnded()
        await acted.withLock { $0 }?.value
        w.records.beforeMove.withLock { $0 = nil }
        if at == .running, !stops {
            // Clearing the old run from the history leaves the run that works on alone.
            #expect(R.live(w).count == 1 && R.live(w).allSatisfy(\.keepRunning))
            return
        }
        #expect(R.live(w).isEmpty && !w.records.runs.contains(where: \.keepRunning))
        #expect(await w.coordinator.activeRuns.isEmpty)
        #expect(w.entries("vms").isEmpty)
        // 12: the person knows why it did not come back.
        #expect(!w.records.restarts.withLock { $0 }.contains { $0.contains("did not come back") })
    }

    /// The old run was replaced long ago, by a run that waits itself now.
    @Test func aStopOfTheOldRunReachesAStoredSuccessor() async throws {
        let w = R.world()
        let template = try await R.template(w)
        let old = try R.leave(w, template, vm: nil) {
            $0.state = .interrupted
            $0.keepRunning = false
        }
        let new = try R.leave(w, template, vm: 902) { run in
            var facts = RunStartFacts(run)!
            facts.continues = old.id
            run.stats = facts.stats
            run.state = .interrupted
            run.vmDiskKept = true
        }
        try await w.coordinator.stop(old.id)
        #expect(w.records.run(new.id)?.keepRunning == false && w.entries("vms").isEmpty)
    }

    // MARK: 4 and 7. A start that fails

    @Test func aStartThatFailsIsTriedAgainWithTheSameDisk() async throws {
        let waits = C.Waits()
        let w = Self.world(waits: waits) { w, seconds in
            if seconds == 10 { w.vms.script.withLock { $0.answer = .ready } }
        }
        let old = try R.leave(w, try await R.template(w), vm: 901)
        w.vms.script.withLock { $0.answer = .status("busy") }
        try await R.boot(w)
        try await R.until { !R.live(w).isEmpty }
        #expect(waits.seen.withLock { $0 } == [5, 10])
        let live = try #require(R.live(w).first)
        #expect(live.keepRunning && live.restartCount == 3)
        // Each try took the one disk from the try before it.
        let took = w.vms.takeOvers.withLock { $0 }.compactMap { $0 }
        #expect(took.count == 3 && took.first?.run == old.id && Set(took.map(\.vm)).count == 3)
        #expect(w.entries("vms") == [try #require(live.vmId).rawValue])
        #expect(await R.notes(w, old.id).contains("Continued in run"))
        try await R.end(w)
    }

    @Test func afterFiveFailuresTheDiskStaysForAResumeByHand() async throws {
        let waits = C.Waits()
        let w = Self.world(waits: waits)
        Self.savesState(w)
        try R.leave(w, try await R.template(w), vm: 901)
        w.vms.script.withLock { $0.answer = .status("busy") }
        try await R.boot(w)
        try await R.until {
            w.records.restarts.withLock { $0 }.contains { $0.contains("did not come back") }
        }
        for run in await w.coordinator.activeRuns { _ = await w.coordinator.end(of: run) }
        #expect(waits.seen.withLock { $0 } == [5, 10, 20, 40])
        #expect(R.live(w).isEmpty && !w.records.runs.contains(where: \.keepRunning))
        let last = try #require(w.records.runs.max { $0.id.rawValue < $1.id.rawValue })
        #expect(await R.notes(w, last.id).contains("did not come back: The guest refused"))
        #expect(w.entries("vms") == [try #require(last.vmId).rawValue])

        w.vms.script.withLock { $0.answer = .ready }
        var request = w.request(arguments: [])
        request.resumeOf = last.id.rawValue
        let new = try await w.coordinator.start(request)
        #expect(
            w.vms.takeOvers.withLock { $0.last }
                == KeptDisk(vm: try #require(last.vmId), run: last.id))
        #expect(try RunResumeTests.argv(w, new.runId) == ["claude", "--continue"])
        try await w.coordinator.stop(new.runId)
        #expect(w.entries("vms").isEmpty)
    }

    /// A start by hand from that disk is not tried again by itself; its failure keeps the disk too.
    @Test func aResumeByHandThatFailsKeepsTheDisk() async throws {
        let w = R.world()
        Self.savesState(w)
        let old = try R.leave(w, try await R.template(w), vm: 901) {
            $0.state = .interrupted
            $0.keepRunning = false
            $0.vmDiskKept = true
        }
        var request = w.request(arguments: [])
        request.resumeOf = old.id.rawValue
        w.vms.script.withLock { $0.answer = .status("busy") }
        await #expect(throws: AviaryError.self) { try await w.coordinator.start(request) }
        for run in await w.coordinator.activeRuns { _ = await w.coordinator.end(of: run) }
        let failed = try #require(w.records.runs.max { $0.id.rawValue < $1.id.rawValue })
        #expect(failed.id != old.id && failed.vmDiskKept && !failed.keepRunning)
        #expect(w.entries("vms") == [try #require(failed.vmId).rawValue])
        w.vms.script.withLock { $0.answer = .ready }
        request.resumeOf = failed.id.rawValue
        let new = try await w.coordinator.start(request)
        #expect(w.vms.takeOvers.withLock { $0.last }??.run == failed.id)
        try await w.coordinator.stop(new.runId)
    }

    /// Another mount, or an image the person names, is no go-on from that disk.
    @Test(arguments: [true, false])
    func aResumeByHandWithOtherMeansLeavesTheDisk(_ mount: Bool) async throws {
        let w = R.world()
        Self.savesState(w)
        let old = try R.leave(w, try await R.template(w), vm: 901) {
            $0.state = .interrupted
            $0.keepRunning = false
            $0.vmDiskKept = true
        }
        var request = w.request(arguments: [])
        request.resumeOf = old.id.rawValue
        if mount {
            // The run had another mount than the files give now.
            var row = try #require(w.records.run(old.id))
            row.filesystemMode = .direct
            w.records.seed(row)
        } else {
            request.imageVersion = 4
        }
        let new = try await w.coordinator.start(request)
        #expect(w.vms.takeOvers.withLock { $0.allSatisfy { $0 == nil } })
        try await w.coordinator.stop(new.runId)
    }

    /// Before the new run has a row: a failure that may pass is tried again under the id that
    /// was promised; an answer about the run is not.
    @Test(arguments: [AviaryError.Code.internal, .invalidState, .configInvalid, .notFound])
    func onlyAnErrorThatIsNoRefusalIsTriedAgain(_ code: AviaryError.Code) async throws {
        let waits = C.Waits()
        let w = Self.world(waits: waits) { w, seconds in
            if seconds == 10 { w.workspaces.failOpen.withLock { $0 = nil } }
        }
        let old = try R.leave(w, try await R.template(w), vm: 901)
        try await w.coordinator.recover()
        w.workspaces.failOpen.withLock { $0 = AviaryError(code, message: "It failed.") }
        await w.coordinator.restartKept()
        await w.coordinator.restartsEnded()
        let again = code == .internal
        #expect(waits.seen.withLock { $0 } == (again ? [5, 10] : []))
        #expect(R.live(w).count == (again ? 1 : 0))
        #expect(await R.notes(w, old.id).contains("did not come back") == !again)
        #expect(w.entries("vms").count == 1, "the disk stays")
        try await R.end(w)
    }

    // MARK: 5. A newer image

    @Test func aRunGoesOnWithTheImageOfItsDisk() async throws {
        let newer = RunImage(
            id: .golden(ImageID(generator: ULIDGenerator())), version: 5, digest: nil,
            disk: URL(fileURLWithPath: "/nonexistent/new.raw"))
        for there in [true, false] {
            let w = R.world()
            Self.savesState(w)
            try R.leave(w, try await R.template(w), vm: 901)
            w.images.decide(.boot(newer, warning: nil))
            if !there {
                w.images.kept.withLock { $0 = [] }
                w.vms.failTakeOver.withLock {
                    $0 = AviaryError(.invalidState, message: "Its image is another one.")
                }
            }
            try await R.boot(w)
            let new = try #require(R.live(w).first)
            let wanted = there ? FakeImages.image.id : newer.id
            #expect(w.vms.startImages.withLock { $0.last } == wanted)
            #expect(new.imageId == wanted)
            #expect(await R.notes(w, new.id).contains("may be missing") == !there)
            #expect(w.entries("vms").contains("vm-901") == !there, "the refused disk stays")
            try await R.end(w)
        }
    }

    /// The checkpoint pauses the VM, which then ends without a shutdown: only the guest's flush
    /// saves what was written last, and the person hears it when that is not certain.
    @Test(arguments: [true, false], [true, false])
    func aDiskThatWasNotSyncedIsSaidWhenItIsUsedAgain(
        _ synced: Bool, _ comesBack: Bool
    ) async throws {
        let fake = FakeCheckpoints()
        let w = World(checkpoints: fake, continueArgs: ["--continue"])
        fake.attach(w.log)
        var config = R.config
        config.restartRule = "always"
        w.config.set(config)
        let run = try await C.start(w)
        let stop: Task<Void, Never>?
        if comesBack {
            stop = nil
            try C.exits(w, run)
        } else {
            stop = Task { [coordinator = w.coordinator] in try? await coordinator.stop(run.id) }
        }
        await RunCheckpointTests.waitFor(w, "send.flush")
        w.vms.firstChannels?.post(.flushed(Flushed(token: "t-1", frozen: 0, synced: synced)))
        await stop?.value
        _ = await w.coordinator.end(of: run.id)
        let said = await R.notes(w, run.id).contains(RunCoordinator.diskUnsyncedNote)
        #expect(said == (comesBack && !synced))
        await w.coordinator.stopRestarts()
    }

    // MARK: 8 and 11. The person changes the mark

    @Test func whatThePersonChoseDuringTheStartWinsOverTheMove() async throws {
        for late in [false, true] {
            let w = R.world()
            try R.leave(w, try await R.template(w), vm: 901)
            w.records.beforeMove.withLock { hook in
                hook = { [records = w.records, coordinator = w.coordinator] _, new in
                    try? await records.setKeepRunning(new, on: true, rule: .never)
                    if !late {
                        try? await coordinator.keepRunningChanged(new, on: true, rule: .never)
                    }
                }
            }
            try await R.boot(w)
            let new = try #require(R.live(w).first)
            if late { try await w.coordinator.keepRunningChanged(new.id, on: true, rule: .never) }
            #expect(w.records.run(new.id)?.restartRule == "never")
            try await w.records.setKeepRunning(new.id, on: false, rule: nil)
            try await w.coordinator.keepRunningChanged(new.id, on: false)
            #expect(w.records.run(new.id)?.keepRunning == false)
            try await R.end(w)
        }
    }

    @Test func offJustBeforeTheMoveIsNotLost() async throws {
        let w = R.world()
        try R.leave(w, try await R.template(w), vm: 901)
        w.records.beforeMove.withLock { hook in
            hook = { [records = w.records] _, new in
                try? await records.setKeepRunning(new, on: false, rule: nil)
            }
        }
        try await R.boot(w)
        let new = try #require(R.live(w).first)
        #expect(new.keepRunning, "the move wrote over it")
        try await w.coordinator.keepRunningChanged(new.id, on: false)
        #expect(w.records.run(new.id)?.keepRunning == false)
        try await R.end(w)
    }

    @Test func aMarkSetWhileTheRunEndsDoesNotStay() async throws {
        let w = C.world(rule: "after-restart")
        let run = try await C.start(w)
        w.vms.holdStop.withLock { $0 = true }
        try C.exits(w, run)
        try await R.until { w.log.has("vms.stop") }
        #expect(await w.coordinator.isEnding(run.id))
        try await w.records.setKeepRunning(run.id, on: true, rule: nil)
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.keepRunningChanged(run.id, on: true)
        }
        w.vms.holdStop.withLock { $0 = false }
        _ = await w.coordinator.end(of: run.id)
        #expect(w.records.run(run.id)?.keepRunning == false)
    }

    // MARK: 9. The disk of a run that waits

    /// The daemon was started again, so it has met none of these disks.
    @Test(arguments: [true, false], [true, false])
    func theDiskOfAWaitingRunGoesWithIt(_ stops: Bool, _ atParent: Bool) async throws {
        let w = R.world()
        let template = try await R.template(w)
        func waits(_ run: inout Run) {
            run.state = .interrupted
            run.vmDiskKept = true
        }
        let old = try R.leave(w, template, vm: 901) {
            waits(&$0)
            $0.keepRunning = !atParent
        }
        var last = old
        if atParent {
            last = try R.leave(w, template, vm: nil) {
                waits(&$0)
                $0.startedAt = nil
                $0.resumeOf = old.id.rawValue
            }
        }
        if stops {
            try await w.coordinator.stop(last.id)
        } else {
            await w.coordinator.willDelete(last.id)
            // The fake finds the VMs of a run by its row, so the row goes afterwards.
            await w.coordinator.runDeleted(last.id)
            w.records.forget(last.id)
        }
        #expect(w.entries("vms").isEmpty)
    }

    /// Negative: a folder nobody marked may hold work that could not be moved out.
    @Test func aDeleteLeavesAFolderThatIsNoKeptDisk() async throws {
        let w = R.world()
        let old = try R.leave(w, try await R.template(w), vm: 901) {
            $0.state = .failed
            $0.keepRunning = false
        }
        await w.coordinator.willDelete(old.id)
        await w.coordinator.runDeleted(old.id)
        #expect(w.entries("vms") == ["vm-901"])
    }

    // MARK: 10. Short runs in a row

    @Test(arguments: [3, 11])
    func shortRunsInARowEndTheChainWhateverTheClockSays(_ minutes: Int) async throws {
        let clock = Mutex<EpochMicroseconds>(1_000_000_000_000)
        let w = Self.world(rule: "always", now: { clock.withLock { $0 } })
        var run = try await C.start(w)
        let short = minutes < 10
        for _ in 0..<(short ? RunCoordinator.restartLimit : 7) {
            clock.withLock { $0 += EpochMicroseconds(minutes) * 60_000_000 }
            try C.exits(w, run)
            run = try await C.next(w, run.id)
        }
        if short {
            clock.withLock { $0 += EpochMicroseconds(minutes) * 60_000_000 }
            try C.exits(w, run)
            try await C.expectOver(w, run.id)
            #expect(await R.notes(w, run.id).contains("restarted too often"))
        } else {
            #expect(w.records.run(run.id)?.restartCount == 1)
            try await R.end(w)
        }
    }
}
