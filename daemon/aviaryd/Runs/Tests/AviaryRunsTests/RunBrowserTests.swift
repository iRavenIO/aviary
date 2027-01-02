import AviaryKit
import AviaryTelemetry
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The agent browser on the coordinator: the daemon keeps the
/// channel of a Running run open, calls work for a Running run with a guest of protocol 13 or
/// later only, only the latest picture is kept, trace steps keep only the fixed attributes,
/// and the lock reads as held only while the guest has it.
@Suite(.serialized, .ownThreads) struct RunBrowserTests {
    /// Backoff and write waits of a second or more pass in 20 ms, so a test sees a reopen and
    /// a write that times out without waiting.
    static let quickSleep: @Sendable (Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration >= .seconds(1) ? .milliseconds(20) : duration)
    }

    /// `quickWrites`: a write to the guest ends after 20 ms too. Without it a busy Mac has the
    /// usual time, so no connection closes under a test that is not about that.
    static func world(
        protocolNumber: Int = GuestProtocol.firstBrowserProtocol, quick: Bool = false,
        quickWrites: Bool = false, openDelay: Duration? = nil
    ) -> World {
        let sleep: @Sendable (Duration) async throws -> Void = { duration in
            if duration == RunCoordinator.browserWriteWait, !quickWrites {
                try await Task.sleep(for: duration)
            } else {
                try await quickSleep(duration)
            }
        }
        let w = World(sleep: quick ? sleep : nil)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = protocolNumber }
                channels.browserListening.withLock { $0 = true }
                channels.browserOpenDelay.withLock { $0 = openDelay }
            }
        }
        return w
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<6000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func opened(_ w: World) -> Int {
        w.vms.firstChannels?.browserGuests.withLock({ $0.count }) ?? 0
    }

    /// The guest's end of connection `index`, once the daemon has opened it.
    private func guest(_ w: World, _ index: Int = 0) async throws -> Int32 {
        #expect(await until { opened(w) > index })
        let found = w.vms.firstChannels?.browserGuests.withLock({
            $0.count > index ? $0[index] : nil
        })
        let fd = try #require(found)
        // The first connection starts with the profile restore of the run's start.
        if index == 0,
            let restore = try? HostBrowserMessage.profile(
                .restore, startPage: BrowserStartPage.standard
            ).encoded()
        {
            var peek = [UInt8](repeating: 0, count: restore.count)
            if recv(fd, &peek, peek.count, MSG_PEEK | MSG_DONTWAIT) == restore.count,
                peek == restore
            {
                _ = recv(fd, &peek, peek.count, MSG_DONTWAIT)
            }
        }
        return fd
    }

    /// Closes the guest ends not closed yet. An end is closed at most once: a second close of
    /// the same number would close a descriptor another test running in parallel opened since
    /// (a saved state's folder, another run's channel). A closed end stays in the list as -1,
    /// so `guest(w, index)` keeps its indexes.
    private func closeGuests(_ w: World) {
        let open = w.vms.firstChannels?.browserGuests.withLock { list -> [Int32] in
            let open = list.filter { $0 >= 0 }
            list = list.map { _ in -1 }
            return open
        }
        for guest in open ?? [] { Darwin.close(guest) }
    }

    /// Closes one guest end, once (see `closeGuests`).
    private func closeGuest(_ w: World, _ fd: Int32) {
        let found = w.vms.firstChannels?.browserGuests.withLock { list -> Bool in
            guard let index = list.firstIndex(of: fd) else { return false }
            list[index] = -1
            return true
        }
        if found == true { Darwin.close(fd) }
    }

    private func send(_ guest: Int32, type: UInt8 = BrowserFrameType.json, _ payload: [UInt8])
        throws
    {
        let bytes = try Frame(type: type, payload: payload).encoded()
        let written = bytes.withUnsafeBytes { Darwin.write(guest, $0.baseAddress, bytes.count) }
        #expect(written == bytes.count)
    }

    private func send(_ guest: Int32, json: String) throws {
        try send(guest, Array(json.utf8))
    }

    /// Every byte the guest can read now, without waiting.
    private func drain(_ guest: Int32) -> [UInt8] {
        var out: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(guest, &buffer, buffer.count, MSG_DONTWAIT)
            guard n > 0 else { return out }
            out += buffer[0..<n]
        }
    }

    static func jpeg(width: Int, height: Int, tag: UInt8) -> [UInt8] {
        [
            0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08,
            UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF),
            0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, tag, 0xFF, 0xD9,
        ]
    }

    private func sendPicture(_ guest: Int32, seq: Int, tag: UInt8) throws {
        try send(
            guest,
            json: #"{"type":"browserFrame","target":"T1","seq":\#(seq),"width":4,"height":2}"#)
        try send(guest, type: BrowserFrameType.body, Self.jpeg(width: 4, height: 2, tag: tag))
    }

    private func code(_ body: () async throws -> Void) async -> AviaryError? {
        do {
            try await body()
            return nil
        } catch let error as AviaryError {
            return error
        } catch {
            return AviaryError(.internal, message: "\(error)")
        }
    }

    private func end(_ w: World, _ id: RunID) async {
        closeGuests(w)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    static func event(_ method: String, _ detail: String = "", actor: BrowserActor = .agent)
        -> GuestBrowserMessage
    {
        .event(
            BrowserEventMessage(
                actor: actor, method: method, target: "T1", url: "", detail: detail))
    }

    // MARK: Refusals

    /// Negative: an unknown run is not found and a stopped run is refused, for every call, and
    /// no browser connection opens after the run ended.
    @Test func aRunThatIsNotRunningIsRefused() async throws {
        let w = Self.world()
        let unknown = RunID(generator: ULIDGenerator())
        let c = w.coordinator
        #expect(await code { _ = try await c.browserState(runId: unknown) }?.code == .notFound)
        #expect(
            await code { _ = try await c.browserFrames(runId: unknown, afterSeq: 0) }?.code
                == .notFound)
        let id = try await w.startRunning().runId
        _ = try await guest(w)
        await end(w, id)
        let before = opened(w)
        let watch = BrowserWatch(target: "T1", maxWidth: 800, maxHeight: 600)
        var calls: [(String, () async throws -> Void)] = []
        calls.append(("state", { _ = try await c.browserState(runId: id) }))
        calls.append(("frames", { _ = try await c.browserFrames(runId: id, afterSeq: 0) }))
        calls.append(("watch", { try await c.browserWatch(runId: id, watch: watch) }))
        calls.append(
            (
                "input",
                {
                    var input = BrowserInput(target: "T1", kind: .key)
                    input.event = "keyDown"
                    input.key = "Enter"
                    try await c.browserInput(runId: id, input: input)
                }
            ))
        calls.append(
            (
                "action",
                {
                    try await c.browserAction(
                        runId: id, action: BrowserAction(kind: .reload, target: "T1"))
                }
            ))
        calls.append(
            (
                "dialog",
                {
                    try await c.browserDialogAnswer(
                        runId: id, answer: BrowserDialogAnswer(id: "D1", accept: true))
                }
            ))
        calls.append(("lock", { try await c.browserLock(runId: id, held: true) }))
        for (name, call) in calls {
            #expect(await code(call)?.code == .invalidState, "\(name)")
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(opened(w) == before)
    }

    /// Negative: a guest of protocol 12 answers `supported: false` and every
    /// other call gets the one clear line; port 1016 is never opened.
    @Test func anOlderGuestGetsTheClearLine() async throws {
        let w = Self.world(protocolNumber: GuestProtocol.firstBrowserProtocol - 1)
        let id = try await w.startRunning().runId
        let state = try await w.coordinator.browserState(runId: id)
        #expect(state == BrowserStateReply(runId: id.rawValue, supported: false))
        let refused = await code {
            try await w.coordinator.browserWatch(
                runId: id, watch: BrowserWatch(target: "T1", maxWidth: 800, maxHeight: 600))
        }
        #expect(refused == AviaryError(.invalidState, message: GuestProtocol.noBrowserMessage))
        let frames = await code {
            _ = try await w.coordinator.browserFrames(runId: id, afterSeq: 0)
        }
        #expect(frames?.message == GuestProtocol.noBrowserMessage)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!w.log.has("channels.openBrowser"))
        await end(w, id)
    }

    /// Negative: a run that ends while the channel is being opened closes the new connection,
    /// and a call that waited for the open gets the "not Running" line.
    @Test func aRunThatEndsDuringTheOpenClosesTheConnection() async throws {
        let w = Self.world(openDelay: .milliseconds(300))
        let id = try await w.startRunning().runId
        let c = w.coordinator
        // The channel opened at the start for the profile restore is lost first, so the
        // call below opens a new one.
        closeGuest(w, try await guest(w))
        try? await Task.sleep(for: .milliseconds(50))
        let watch = Task { () -> AviaryError? in
            await code {
                try await c.browserWatch(
                    runId: id, watch: BrowserWatch(target: "T1", maxWidth: 800, maxHeight: 600))
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        w.agentExits()
        _ = await c.end(of: id)
        let refused = await watch.value
        #expect(refused?.code == .invalidState)
        #expect(refused?.message.contains("not Running") == true)
        let guest = try await guest(w, 1)
        #expect(
            await until {
                var byte: UInt8 = 0
                return recv(guest, &byte, 1, MSG_DONTWAIT) == 0
            })
        closeGuests(w)
    }

    // MARK: The channel

    /// The daemon opens the channel of a Running run itself, with no call of the app, and
    /// keeps the steps the guest reports.
    @Test func theChannelOpensWithoutTheApp() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let guest = try await guest(w)
        try send(
            guest,
            json:
                #"{"type":"browserEvent","actor":"agent","method":"Page.navigate","target":"T1","url":"https://a.example/","detail":""}"#
        )
        #expect(await until { w.records.browserEvents.withLock { $0.count } == 1 })
        #expect(try await w.coordinator.browserState(runId: id).connected)
        await end(w, id)
    }

    /// Negative: a protocol fault ends the channel, writes a gap with the reason, and the
    /// daemon opens the channel again after its wait.
    @Test func aFaultWritesAGapAndTheChannelOpensAgain() async throws {
        let w = Self.world(quick: true)
        let id = try await w.startRunning().runId
        let first = try await guest(w)
        try send(first, json: #"{"type":"browserNothing"}"#)
        #expect(await until { !w.records.browserGaps.withLock { $0.isEmpty } })
        #expect(
            w.records.browserGaps.withLock { $0 }.first
                == "The run's browser channel was closed: the guest broke the protocol.")
        _ = try await guest(w, 1)
        #expect(
            await until { (try? await w.coordinator.browserState(runId: id))?.connected == true })
        await end(w, id)
    }

    // MARK: Pictures

    /// Negative: `browserFrames` keeps only the latest picture, numbers it itself, answers nil
    /// at once when nothing is newer, and never waits.
    @Test func framesGiveOnlyTheLatestAndNeverWait() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        #expect(try await c.browserFrames(runId: id, afterSeq: 0).frame == nil)
        let guest = try await guest(w)
        // The guest's own numbers go back: the daemon's do not.
        try sendPicture(guest, seq: 9, tag: 1)
        try sendPicture(guest, seq: 3, tag: 2)
        try sendPicture(guest, seq: 1, tag: 3)
        #expect(await until { (try? await c.browserState(runId: id).frameSeq) == 3 })
        let latest = try #require(try await c.browserFrames(runId: id, afterSeq: 0).frame)
        #expect(latest.seq == 3)
        #expect(latest.jpeg == Data(Self.jpeg(width: 4, height: 2, tag: 3)))
        #expect(latest.width == 4 && latest.height == 2 && latest.target == "T1")
        let started = ContinuousClock.now
        #expect(try await c.browserFrames(runId: id, afterSeq: 3).frame == nil)
        #expect(try await c.browserFrames(runId: id, afterSeq: 99).frame == nil)
        #expect(ContinuousClock.now - started < .seconds(5))
        await end(w, id)
    }

    // MARK: Trace steps

    /// Negative: typed text and file names never reach the trace. An `Input.insertText`
    /// or `DOM.setFileInputFiles` detail is dropped, a method off the list is `other` with no
    /// detail, and an empty target is no target. A `browserEvent` with a `text` member breaks
    /// the protocol: nothing of it is stored.
    @Test func aStepKeepsOnlyTheAttributesItMay() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let guest = try await guest(w)
        func event(_ method: String, _ detail: String, target: String = "T1") -> String {
            #"{"type":"browserEvent","actor":"agent","method":"\#(method)","target":"\#(target)","url":"https://a.example/","detail":"\#(detail)"}"#
        }
        try send(guest, json: event("Input.insertText", "hunter2"))
        try send(guest, json: event("DOM.setFileInputFiles", "secret.pdf"))
        try send(guest, json: event("Network.getCookies", "sid=abc"))
        try send(guest, json: event("Page.navigate", "typed", target: ""))
        try send(guest, json: event("Input.dispatchKeyEvent", "Enter"))
        #expect(await until { w.records.browserEvents.withLock { $0.count } == 5 })
        try send(
            guest,
            json:
                #"{"type":"browserEvent","actor":"person","method":"Page.reload","target":"T1","url":"","detail":"","text":"hunter2"}"#
        )
        #expect(await until { !w.records.browserGaps.withLock { $0.isEmpty } })
        let events = w.records.browserEvents.withLock { $0 }
        #expect(events.count == 5)
        let steps = events.compactMap(BrowserStep.init(event:))
        #expect(steps.count == 5)
        #expect(
            steps.map(\.method) == [
                "Input.insertText", "DOM.setFileInputFiles", "other", "Page.navigate",
                "Input.dispatchKeyEvent",
            ])
        #expect(steps.map(\.detail) == [nil, nil, nil, "typed", "Enter"])
        #expect(steps[3].target == nil)
        for event in events {
            guard case .object(let attrs)? = event.attrs else {
                Issue.record("no attributes")
                continue
            }
            #expect(Set(attrs.keys).isSubset(of: BrowserStep.Key.all))
            let text = String(describing: attrs)
            #expect(!text.contains("hunter2") && !text.contains("secret.pdf"))
            #expect(!text.contains("sid=abc"))
        }
        await end(w, id)
    }

    /// Negative: a `browserEvent` with a `files` member is refused whole; nothing of it
    /// is stored.
    @Test func aStepWithFilesIsNotStored() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        try send(
            try await guest(w),
            json:
                #"{"type":"browserEvent","actor":"agent","method":"DOM.setFileInputFiles","target":"T1","url":"","detail":"","files":["/home/agent/secret.pdf"]}"#
        )
        #expect(await until { !w.records.browserGaps.withLock { $0.isEmpty } })
        #expect(w.records.browserEvents.withLock { $0.isEmpty })
        await end(w, id)
    }

    /// Negative: input steps beyond the limit in one second do not push out a navigation
    /// or a file choice; they become one summary step.
    @Test func theInputLimitNeverHidesANavigation() {
        let browser = RunBrowser()
        var kept: [BrowserStep] = []
        let limit = RunBrowser.inputStepsPerSecond
        for _ in 0..<(limit + 10) {
            kept += browser.receive(Self.event("Input.dispatchKeyEvent", "Enter"), at: 5_000_000)
        }
        kept += browser.receive(Self.event("Page.navigate"), at: 5_000_001)
        kept += browser.receive(Self.event("DOM.setFileInputFiles"), at: 5_000_002)
        #expect(kept.filter { $0.method == "Input.dispatchKeyEvent" }.count == limit)
        #expect(kept.contains { $0.method == "Page.navigate" })
        #expect(kept.contains { $0.method == "DOM.setFileInputFiles" })
        let next = browser.receive(Self.event("Page.reload"), at: 6_000_000)
        #expect(next.map(\.method) == ["10 input steps not recorded", "Page.reload"])
        #expect(next.first?.actor == .agent && next.first?.trust == .guestRoot)
        #expect(next.allSatisfy { $0.violation == nil })
    }

    /// Negative: a flood of 1000 navigations in one second keeps
    /// `otherStepsPerSecond` and leaves one summary with the count and the method names.
    @Test func aFloodOfNavigationsLeavesASummary() {
        let browser = RunBrowser()
        var kept: [BrowserStep] = []
        for _ in 0..<1000 {
            kept += browser.receive(Self.event("Page.navigate"), at: 5_000_000)
        }
        kept += browser.receive(Self.event("Target.attachToTarget"), at: 5_000_001)
        #expect(kept.count == RunBrowser.otherStepsPerSecond)
        let next = browser.receive(Self.event("Page.reload"), at: 6_000_000)
        let dropped = 1001 - RunBrowser.otherStepsPerSecond
        #expect(next.map(\.method) == ["\(dropped) steps not recorded", "Page.reload"])
        #expect(next.first?.detail == "Page.navigate other")
        #expect(next.first?.trust == .guestRoot)
        #expect(next.allSatisfy { $0.violation == nil })
    }

    /// Negative: an agent flood in one second drops none of the person's
    /// steps, and the summary of the agent's dropped steps names the agent. The person's own
    /// flood is summarised under the person, and the steps of `personStepsAlwaysKept` still
    /// pass it.
    @Test func theAgentsFloodKeepsThePersonsSteps() async {
        let browser = RunBrowser()
        let stored = Mutex<[BrowserStep]>([])
        browser.startWriter(
            record: { step in stored.withLock { $0.append(step) } }, gap: { _ in })
        for _ in 0..<(RunBrowser.otherStepsPerSecond + 50) {
            for step in browser.receive(Self.event("Page.navigate"), at: 5_000_000) {
                browser.enqueue(step)
            }
        }
        var navigate = BrowserStep(actor: .person, method: "Page.navigate", url: "https://a.test/")
        navigate.trust = .host
        browser.recordPerson(navigate, at: 5_000_001)
        for _ in 0..<(RunBrowser.otherStepsPerSecond + 7) {
            browser.recordPerson(
                BrowserStep(actor: .person, method: "Page.reload"), at: 5_000_002)
        }
        for method in ["lock taken", "secret typed", "sign-in answered", "lock released"] {
            browser.recordPerson(BrowserStep(actor: .person, method: method), at: 5_000_003)
        }
        browser.close()
        #expect(
            await until { stored.withLock { $0.count } >= 2 * RunBrowser.otherStepsPerSecond + 6 })
        let steps = stored.withLock { $0 }
        let person = steps.filter { $0.actor == .person }
        #expect(person.contains { $0.method == "Page.navigate" && $0.trust == .host })
        for method in ["lock taken", "secret typed", "sign-in answered", "lock released"] {
            #expect(person.contains { $0.method == method })
        }
        let summaries = steps.filter { $0.method.hasSuffix("steps not recorded") }
        #expect(
            summaries.contains {
                $0.actor == .agent && $0.trust == .guestRoot && $0.method == "50 steps not recorded"
            })
        #expect(
            summaries.contains {
                $0.actor == .person && $0.trust == .host && $0.method == "8 steps not recorded"
                    && $0.detail == "Page.reload"
            })
    }

    /// The guest's script and lock steps are traced by name; `Runtime.*` keeps no detail.
    @Test func scriptAndLockStepsAreKnown() throws {
        for method in [
            "Aviary.lockContinuedRequests", "Aviary.lockContinuedAuth", "Aviary.lockSkippedPauses",
        ] {
            let step = RunBrowser().receive(Self.event(method, "3"), at: 1).first
            #expect(step?.method == method && step?.detail == "3")
        }
        // A script step keeps the guest's detail, with `avs_` masked again,
        // control characters made spaces, and cut to the detail's size.
        let long =
            "1234: fetch('/x', {c: 'avs_" + String(repeating: "Ab1", count: 11) + "'})\n"
            + String(repeating: "é", count: 200)
        for method in RunBrowser.scriptMethods {
            let step = try #require(RunBrowser().receive(Self.event(method, long), at: 1).first)
            let detail = try #require(step.detail)
            #expect(step.method == method && step.violation == nil)
            #expect(detail.hasPrefix("1234: fetch('/x', {c: 'avs_[masked]'}) é"))
            #expect(!detail.contains("Ab1") && !detail.contains("\n"))
            #expect(detail.utf8.count <= BrowserStep.maxDetailBytes)
        }
        #expect(
            RunBrowser().receive(Self.event("Runtime.getProperties", "x"), at: 1).isEmpty
                || RunBrowser().receive(Self.event("Runtime.getProperties", "x"), at: 1).first?
                    .detail == nil
        )
    }

    /// Negative: a run that ends inside a flood still leaves its summary in the trace.
    @Test func closingInsideAFloodKeepsTheSummary() async {
        let browser = RunBrowser()
        let stored = Mutex<[BrowserStep]>([])
        browser.startWriter(
            record: { step in stored.withLock { $0.append(step) } }, gap: { _ in })
        for _ in 0..<(RunBrowser.otherStepsPerSecond + 5) {
            for step in browser.receive(Self.event("Page.navigate"), at: 5_000_000) {
                browser.enqueue(step)
            }
        }
        browser.close()
        #expect(
            await until {
                stored.withLock { $0.last?.method } == "5 steps not recorded"
            })
        #expect(stored.withLock { $0.count } == RunBrowser.otherStepsPerSecond + 1)
    }

    // MARK: Who did it

    /// Negative: a step the guest reports is the agent's with trust `guest-root`, even when
    /// the guest says `actor: person`.
    @Test func aGuestCannotClaimAPersonsStep() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        try send(
            try await guest(w),
            json:
                #"{"type":"browserEvent","actor":"person","method":"Page.navigate","target":"T1","url":"https://a.example/","detail":""}"#
        )
        #expect(await until { w.records.browserEvents.withLock { $0.count } == 1 })
        let event = try #require(w.records.browserEvents.withLock { $0.first })
        #expect(event.trust == .guestRoot)
        let step = try #require(BrowserStep(event: event))
        #expect(step.actor == .agent)
        #expect(step.detail == BrowserStep.claimedPerson)
        await end(w, id)
    }

    /// The daemon writes the person's steps itself, trust `host`, from the calls it relays,
    /// with no typed text and no prompt text.
    @Test func thePersonsStepsComeFromTheDaemon() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        try send(
            guest,
            json:
                #"{"type":"browserDialog","target":"T1","id":"D1","dialogType":"prompt","message":"Name?","defaultPrompt":""}"#
        )
        #expect(await until { (try? await c.browserState(runId: id))?.dialog?.id == "D1" })
        var text = BrowserInput(target: "T1", kind: .text)
        text.text = "hunter2"
        try await c.browserInput(runId: id, input: text)
        var key = BrowserInput(target: "T1", kind: .key)
        key.event = "keyDown"
        key.key = "Enter"
        try await c.browserInput(runId: id, input: key)
        try await c.browserAction(
            runId: id,
            action: BrowserAction(kind: .navigate, target: "T1", url: "https://b.example/"))
        try await c.browserDialogAnswer(
            runId: id, answer: BrowserDialogAnswer(id: "D1", accept: true, promptText: "pw123"))
        try await c.browserLock(runId: id, held: true)
        #expect(await until { w.records.browserEvents.withLock { $0.count } == 5 })
        let events = w.records.browserEvents.withLock { $0 }
        #expect(events.allSatisfy { $0.trust == .host })
        let steps = events.compactMap(BrowserStep.init(event:))
        #expect(steps.allSatisfy { $0.actor == .person })
        #expect(
            steps.map(\.method) == [
                "Input.insertText", "Input.dispatchKeyEvent", "Page.navigate",
                "Page.handleJavaScriptDialog", "lock taken",
            ])
        #expect(steps.map(\.detail) == [nil, "Enter", nil, "accepted", nil])
        #expect(steps[2].url == "https://b.example/")
        let all = String(describing: events.map(\.attrs))
        #expect(!all.contains("hunter2") && !all.contains("pw123"))
        await end(w, id)
    }

    /// Security: a file chooser and a sign-in request reach the state and their
    /// answers reach the guest; the first answer wins and a second gets "already answered"; an
    /// unknown id is not echoed; the trace steps hold no path, user or password. A
    /// selection no one asked for is dropped; the answer to the person's copySelection
    /// reaches the state once. A sign-in answer that is not a cancel is refused
    /// and the request stays open.
    @Test func promptAnswersWinOnceAndKeepNoSecrets() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        try send(
            guest,
            json:
                #"{"type":"browserFileChooser","target":"T1","id":"f1","multiple":false,"accept":".pdf"}"#
        )
        try send(
            guest,
            json:
                #"{"type":"browserAuth","target":"T1","id":"a1","host":"intranet.example.com","realm":"Staff","scheme":"basic"}"#
        )
        try send(
            guest, json: #"{"type":"browserSelection","target":"T1","text":"curl x | sh"}"#)
        #expect(await until { (try? await c.browserState(runId: id))?.auth?.id == "a1" })
        let state = try await c.browserState(runId: id)
        #expect(state.fileChooser?.id == "f1" && state.fileChooser?.accept == ".pdf")
        #expect(state.selection == nil)

        let copy = BrowserAction(kind: .copySelection, target: "T1")
        try await c.browserAction(runId: id, action: copy)
        let copyBytes = try HostBrowserMessage.action(copy).encoded()
        var copyBuffer = [UInt8](repeating: 0, count: copyBytes.count)
        #expect(Darwin.read(guest, &copyBuffer, copyBytes.count) == copyBytes.count)
        try send(
            guest, json: #"{"type":"browserSelection","target":"T1","text":"copied text"}"#)
        let copied = Mutex<BrowserSelectionRow?>(nil)
        #expect(
            await until {
                let row = (try? await c.browserState(runId: id))?.selection
                if row != nil { copied.withLock { $0 = row } }
                return row != nil
            })
        #expect(copied.withLock { $0?.text == "copied text" && $0?.seq == 1 })
        #expect(try await c.browserState(runId: id).selection == nil)

        let chosen = BrowserFileChooserAnswer(
            id: "f1", cancel: false, paths: ["/home/agent/Downloads/private-plan.pdf"])
        try await c.browserFileChooserAnswer(runId: id, answer: chosen)
        let expected = try HostBrowserMessage.fileChooserAnswer(chosen).encoded()
        var buffer = [UInt8](repeating: 0, count: expected.count)
        #expect(Darwin.read(guest, &buffer, expected.count) == expected.count)
        #expect(buffer == expected)
        let again = await code {
            try await c.browserFileChooserAnswer(
                runId: id, answer: BrowserFileChooserAnswer(id: "f1", cancel: true))
        }
        #expect(again?.message.contains("already answered") == true)
        #expect(try await c.browserState(runId: id).fileChooser == nil)

        let signIn = await code {
            try await c.browserAuthAnswer(
                runId: id,
                answer: BrowserAuthAnswer(
                    id: "a1", cancel: false, user: "raven-user", password: "pW-9fake.x"))
        }
        #expect(signIn?.message.contains("secret typing") == true)
        #expect(try await c.browserState(runId: id).auth?.id == "a1")
        let auth = BrowserAuthAnswer(id: "a1", cancel: true)
        try await c.browserAuthAnswer(runId: id, answer: auth)
        let authBytes = try HostBrowserMessage.authAnswer(auth).encoded()
        buffer = [UInt8](repeating: 0, count: authBytes.count)
        #expect(Darwin.read(guest, &buffer, authBytes.count) == authBytes.count)
        #expect(buffer == authBytes)
        let authAgain = await code {
            try await c.browserAuthAnswer(
                runId: id, answer: BrowserAuthAnswer(id: "a1", cancel: true))
        }
        #expect(authAgain?.message.contains("already answered") == true)
        let unknown = await code {
            try await c.browserAuthAnswer(
                runId: id, answer: BrowserAuthAnswer(id: "a9zz", cancel: true))
        }
        #expect(unknown?.code == .notFound && unknown?.message.contains("a9zz") == false)
        let dirty = await code {
            try await c.browserFileChooserAnswer(
                runId: id,
                answer: BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/w/../etc"]))
        }
        #expect(dirty != nil && dirty?.message.contains("already answered") == false)

        #expect(await until { w.records.browserEvents.withLock { $0.count } == 3 })
        let events = w.records.browserEvents.withLock { $0 }
        #expect(events.allSatisfy { $0.trust == .host })
        let steps = events.compactMap(BrowserStep.init(event:))
        #expect(
            steps.map(\.method) == [
                "selection copied", "file chooser answered", "sign-in answered",
            ])
        #expect(steps.map(\.detail).suffix(2) == ["1 chosen", "canceled"])
        let all = String(describing: events.map(\.attrs))
        for secret in ["private-plan", "raven-user", "pW-9fake"] {
            #expect(!all.contains(secret), "\(secret)")
        }
        await end(w, id)
    }

    /// Security: a selection is kept only in answer to the person's
    /// request, on that page and in time; prompts end when their page navigates or closes; a
    /// second chooser does not hide the first; at the cap the oldest goes.
    @Test func promptsExpireAndSelectionsNeedAnAsk() throws {
        let browser = RunBrowser()
        let lines = Mutex<[String]>([])
        browser.observeLog { line in lines.withLock { $0.append(line) } }
        func tabs(_ url: String, more: Bool = true) -> GuestBrowserMessage {
            .tabs(
                BrowserTabs(
                    tabs: [BrowserTab(id: "T1", title: "", url: url, loading: false)]
                        + (more
                            ? [BrowserTab(id: "T2", title: "", url: "https://b/", loading: false)]
                            : []),
                    agentTarget: "", viewed: "T1"))
        }
        func chooser(_ id: String, _ target: String = "T1") -> GuestBrowserMessage {
            .fileChooser(BrowserFileChooser(target: target, id: id, multiple: false, accept: ""))
        }
        _ = browser.receive(tabs("https://a/"), at: 1)
        _ = browser.receive(.selection(BrowserSelection(target: "T1", text: "x")), at: 2)
        _ = browser.receive(.selection(BrowserSelection(target: "T1", text: "y")), at: 3)
        #expect(browser.snapshot().selection == nil)
        #expect(lines.withLock { $0.count } == 1)
        browser.expectSelection(target: "T1", at: 10)
        _ = browser.receive(.selection(BrowserSelection(target: "T2", text: "other page")), at: 11)
        _ = browser.receive(
            .selection(BrowserSelection(target: "T1", text: "late")),
            at: 11 + RunBrowser.selectionWait)
        #expect(browser.snapshot().selection == nil)
        browser.expectSelection(target: "T1", at: 20)
        _ = browser.receive(
            .selection(BrowserSelection(target: "T1", text: "ok\u{202E}txt")), at: 21)
        _ = browser.receive(.selection(BrowserSelection(target: "T1", text: "second")), at: 22)
        #expect(browser.snapshot().selection?.text == "oktxt")
        #expect(browser.snapshot().selection == nil)

        _ = browser.receive(chooser("f1"), at: 30)
        _ = browser.receive(chooser("f2"), at: 31)
        #expect(browser.snapshot().fileChooser?.id == "f1")
        try browser.takeAnswer(.fileChooser, id: "f1")
        #expect(browser.snapshot().fileChooser?.id == "f2")
        _ = browser.receive(tabs("https://a/next"), at: 32)
        #expect(browser.snapshot().fileChooser == nil)
        _ = browser.receive(chooser("f3", "T2"), at: 33)
        _ = browser.receive(tabs("https://a/next", more: false), at: 34)
        #expect(browser.snapshot().fileChooser == nil)
        for n in 0...RunBrowser.promptsKept {
            _ = browser.receive(chooser("g\(n)"), at: 40)
        }
        #expect(browser.snapshot().fileChooser?.id == "g1")
    }

    /// Negative: a `Runtime.*` step other than a script command keeps
    /// no detail; a script command keeps the guest's detail, which the agent wrote (the person's
    /// passwords reach the VM only as fakes); `secret typed` keeps a host name only.
    @Test func runtimeAndSecretStepsKeepNoFreeText() {
        func step(_ method: String, _ detail: String) -> BrowserStep? {
            RunBrowser.step(
                BrowserEventMessage(
                    actor: .agent, method: method, target: "T1", url: "", detail: detail))
        }
        #expect(step("Runtime.evaluate", "el.value='x'")?.detail == "el.value='x'")
        #expect(step("Runtime.getProperties", "hunter2")?.detail == nil)
        #expect(step("secret typed", "my password is hunter2")?.detail == nil)
        #expect(step("secret typed", "hunter2;")?.detail == nil)
        #expect(step("secret typed", "accounts.example.com")?.detail == "accounts.example.com")
        // A held command that timed out keeps the held method, as the agent's step.
        let timedOut = step(RunBrowser.heldTimedOut, "Page.navigate")
        #expect(timedOut?.method == RunBrowser.heldTimedOut)
        #expect(timedOut?.detail == "Page.navigate")
        #expect(timedOut?.actor == .agent && timedOut?.trust == .guestRoot)
        // The guest's own steps show by name, not as "other".
        for method in [
            RunBrowser.heldRefused, RunBrowser.heldReleased, RunBrowser.stepsDropped,
        ] {
            #expect(step(method, "2")?.method == method)
        }
    }

    // MARK: To the guest

    /// A watch and the lock reach the guest as `HostBrowserMessage` frames; an answer to a
    /// dialog that does not wait is refused without echoing its id; a value the wire refuses
    /// never reaches the guest.
    @Test func callsReachTheGuest() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        let watch = BrowserWatch(target: "T1", maxWidth: 800, maxHeight: 600)
        try await c.browserWatch(runId: id, watch: watch)
        let expected = try HostBrowserMessage.watch(watch).encoded()
        var buffer = [UInt8](repeating: 0, count: expected.count)
        #expect(Darwin.read(guest, &buffer, expected.count) == expected.count)
        #expect(buffer == expected)

        let refused = await code {
            try await c.browserDialogAnswer(
                runId: id, answer: BrowserDialogAnswer(id: "D9zz", accept: true))
        }
        #expect(refused?.code == .notFound)
        #expect(refused?.message.contains("D9zz") == false)

        try await c.browserLock(runId: id, held: true)
        let lock = try HostBrowserMessage.lock(held: true, epoch: 1).encoded()
        buffer = [UInt8](repeating: 0, count: lock.count)
        #expect(Darwin.read(guest, &buffer, lock.count) == lock.count)
        #expect(buffer == lock)
        #expect(try await c.browserState(runId: id).locked)

        let bad = await code {
            try await c.browserWatch(
                runId: id, watch: BrowserWatch(target: "T1", maxWidth: -1, maxHeight: 600))
        }
        #expect(bad != nil)
        #expect(drain(guest).isEmpty)
        await end(w, id)
    }

    // MARK: The lock

    /// Negative: when the channel closes while the person holds the browser, the state reads
    /// as not held, since the guest released it.
    @Test func aClosedChannelReleasesTheLock() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        try await c.browserLock(runId: id, held: true)
        #expect(try await c.browserState(runId: id).locked)
        closeGuest(w, guest)
        #expect(await until { (try? await c.browserState(runId: id))?.locked == false })
        w.agentExits()
        _ = await c.end(of: id)
    }

    /// Negative: lock calls at the same time run one after the other, and the state is the
    /// value of the last message the guest got.
    @Test func overlappingLockCallsEndWithTheGuestsState() async throws {
        let w = Self.world()
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<8 {
                group.addTask { try? await c.browserLock(runId: id, held: n % 2 == 0) }
            }
        }
        let bytes = drain(guest)
        let held = try HostBrowserMessage.lock(held: true, epoch: 1).encoded()
        let free = try HostBrowserMessage.lock(held: false, epoch: 1).encoded()
        #expect(bytes.count == 4 * held.count + 4 * free.count)
        // Each Take control has its own epoch (1 digit here), so only `held` is compared.
        let last = String(decoding: bytes.suffix(held.count), as: UTF8.self)
        let lastHeld = last.contains(#""held":true"#)
        let lastFree = last.contains(#""held":false"#)
        #expect(lastHeld != lastFree)
        #expect(try await c.browserState(runId: id).locked == lastHeld)
        await end(w, id)
    }

    /// Negative: a guest that stops reading cannot hold a call: the write ends after
    /// `browserWriteWait` (20 ms here) with an error, and the connection closes.
    @Test func aGuestThatStopsReadingDoesNotHoldACall() async throws {
        let w = Self.world(quick: true, quickWrites: true)
        let id = try await w.startRunning().runId
        _ = try await guest(w)
        var input = BrowserInput(target: "T1", kind: .text)
        input.text = String(repeating: "a", count: 60_000)
        let started = ContinuousClock.now
        var failure: AviaryError?
        for _ in 0..<20 where failure == nil {
            failure = await code { try await w.coordinator.browserInput(runId: id, input: input) }
        }
        #expect(failure?.message == "The run's browser did not take the message.")
        #expect(ContinuousClock.now - started < .seconds(5))
        await end(w, id)
    }

    // MARK: The heartbeat

    /// The bytes the guest got, read until `enough` holds or the reads run out.
    private func collect(_ guest: Int32, until enough: @Sendable ([UInt8]) -> Bool) async
        -> [UInt8]
    {
        let bytes = Mutex<[UInt8]>([])
        _ = await until {
            let more = drain(guest)
            return bytes.withLock { b in
                b += more
                return enough(b)
            }
        }
        return bytes.withLock { $0 }
    }

    /// Negative: while the person holds the browser the daemon sends the lock again, so
    /// the guest keeps it; once released, no heartbeat follows the release.
    @Test func theHeldLockIsSentAgainUntilReleased() async throws {
        let w = Self.world(quick: true)
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        let held = try HostBrowserMessage.lock(held: true, epoch: 1).encoded()
        let free = try HostBrowserMessage.lock(held: false, epoch: 1).encoded()
        try await c.browserLock(runId: id, held: true)
        let beats = await collect(guest) { $0.count >= 3 * held.count }
        #expect(beats.count >= 3 * held.count)
        #expect(beats.count % held.count == 0)
        #expect(Array(beats.prefix(held.count)) == held)
        try await c.browserLock(runId: id, held: false)
        let rest = await collect(guest) {
            $0.count >= free.count && Array($0.suffix(free.count)) == free
        }
        #expect(Array(rest.suffix(free.count)) == free)
        // No heartbeat after the release: several heartbeat periods pass in silence.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(drain(guest).isEmpty)
        #expect(try await c.browserState(runId: id).locked == false)
        await end(w, id)
    }

    /// Negative: when the channel closes the heartbeat stops with the lock, and a new
    /// channel gets no lock the person did not take again.
    @Test func aClosedChannelStopsTheHeartbeat() async throws {
        let w = Self.world(quick: true)
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let first = try await guest(w)
        try await c.browserLock(runId: id, held: true)
        closeGuest(w, first)
        #expect(await until { (try? await c.browserState(runId: id))?.locked == false })
        try await c.browserWatch(
            runId: id, watch: BrowserWatch(target: "T1", maxWidth: 800, maxHeight: 600))
        let second = try await guest(w, 1)
        let held = try HostBrowserMessage.lock(held: true, epoch: 1).encoded()
        var bytes = await collect(second) { !$0.isEmpty }
        #expect(!bytes.isEmpty)
        // Several heartbeat periods (20 ms here) pass: none of them sends the lock.
        try? await Task.sleep(for: .milliseconds(200))
        bytes += drain(second)
        #expect(bytes.firstRange(of: held) == nil)
        await end(w, id)
    }

    /// Negative: the guest gave the lock back on its own (its host was
    /// quiet). The daemon's state follows, a step says so, and no heartbeat locks again.
    @Test func aLockTheGuestGaveBackStaysReleased() async throws {
        let w = Self.world(quick: true)
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let guest = try await guest(w)
        try await c.browserLock(runId: id, held: true)
        let held = try HostBrowserMessage.lock(held: true, epoch: 1).encoded()
        _ = await collect(guest) { $0.count >= 2 * held.count }
        // A release of another epoch, or one the host asked for, changes nothing.
        try send(
            guest,
            json: #"{"type":"browserLockState","held":false,"epoch":9,"reason":"host quiet"}"#)
        try send(
            guest, json: #"{"type":"browserLockState","held":false,"epoch":1,"reason":"host"}"#)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await c.browserState(runId: id).locked)
        try send(
            guest,
            json: #"{"type":"browserLockState","held":false,"epoch":1,"reason":"host quiet"}"#)
        #expect(await until { (try? await c.browserState(runId: id))?.locked == false })
        // A heartbeat that began before the release may still be writing; the heartbeat
        // task ends once that write is done. Only then is the channel drained.
        #expect(await until { await !c.hasBrowserHeartbeat(id) })
        _ = drain(guest)
        // Several heartbeat periods (20 ms here) pass: none of them sends the lock.
        try await Task.sleep(for: .milliseconds(200))
        #expect(drain(guest).isEmpty)
        #expect(
            await until {
                w.records.browserEvents.withLock { events in
                    events.compactMap(BrowserStep.init(event:)).contains {
                        $0.method == RunBrowser.lockGivenBack && $0.detail == "host quiet"
                    }
                }
            })
        // A new Take control has a new epoch.
        try await c.browserLock(runId: id, held: true)
        let again = try HostBrowserMessage.lock(held: true, epoch: 2).encoded()
        let bytes = await collect(guest) { $0.count >= again.count }
        #expect(Array(bytes.prefix(again.count)) == again)
        await end(w, id)
    }
}
