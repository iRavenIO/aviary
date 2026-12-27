import AviaryCredentials
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

// `set-mode`, and event and capture records through the run's reader.

private func controlBytes(_ messages: [GatewayControl]) throws -> [UInt8] {
    try messages.flatMap { try GatewayWire.frame($0).bytes }
}

private let eventBody =
    #"{"ts":1,"kind":"user","origin":"request","status":"ok","summary":"hi"}"#
private let captureBody =
    #"{"version":2,"exchange":1,"part":"request-body","seq":0,"data":"eA==","last":true,"cut":false,"size":1,"sha384":"d752c2c51fba0e29aa190570a9d4253e44077a058d3297fa3a5630d5bd012622f97c28acaed313b5c83bb990caa7da85"}"#

@Suite(.serialized) struct ModeTests {
    @Test func theSetModeFrameHasTheTypeWordAndOneField() throws {
        for mode in [GatewayMode.open, .allowlist] {
            let text = String(
                decoding: try GatewayWire.frame(.setMode(mode: mode, agentRules: [])).bytes
                    .dropFirst(4),
                as: UTF8.self)
            #expect(
                text
                    == "{\"version\":1,\"type\":\"set-mode\",\"body\":{\"mode\":\"\(mode.rawValue)\",\"agentRules\":[]}}"
            )
        }
        // It is a control message, never a record.
        let payload = Array(#"{"version":1,"type":"set-mode","body":{"mode":"open"}}"#.utf8)
        #expect(throws: GatewayWireError(.wrongChannel, "")) {
            try GatewayWire.decodeRecord(payload)
        }
    }

    @Test func aSwitchGoesToAllThreeHelpersAndShowsInThePolicy() async throws {
        let fake = try FakeGateway()
        let plan = fake.plan()
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        #expect(try #require(gateway.livePolicy()).mode == .allowlist)
        #expect(try gateway.push(setMode: .open) == .allowlist)
        #expect(try #require(gateway.livePolicy()).mode == .open)
        #expect(try gateway.push(setMode: .allowlist) == .open)
        #expect(try #require(gateway.livePolicy()).mode == .allowlist)
        await gateway.stop()

        let start = GatewayControl.start(plan.start)
        let expected = try controlBytes([
            start, .setMode(mode: .open, agentRules: []),
            .setMode(mode: .allowlist, agentRules: []), .stop(reason: nil),
        ])
        #expect(fake.contents(.proxy, "control") == expected)
        #expect(
            fake.contents(.injector, "control")
                == (try controlBytes([
                    .injectorConfig(plan.injectorConfig), start,
                    .setMode(mode: .open, agentRules: []),
                    .setMode(mode: .allowlist, agentRules: []), .stop(reason: nil),
                ])))
        #expect(
            fake.contents(.netstack, "control")
                == (try controlBytes([
                    start, .setMode(mode: .open, agentRules: []),
                    .setMode(mode: .allowlist, agentRules: []), .stop(reason: nil),
                ])))
    }

    @Test func aGatewayThatIsNotRunningTakesNoSwitch() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        await gateway.stop()
        let error = #expect(throws: AviaryError.self) { try gateway.push(setMode: .open) }
        #expect(error?.code == .invalidState)
        #expect(
            !String(decoding: fake.contents(.proxy, "control"), as: UTF8.self).contains("set-mode"))
    }

    /// A helper that is gone when the message goes out stops the gateway, once.
    @Test func aFailedSendFailsClosed() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        let pids = fake.pids
        kill(try #require(pids[.injector]), SIGKILL)
        var refused = false
        for _ in 0..<200 where !refused {
            do { try gateway.push(setMode: .open) } catch { refused = true }
            if !refused { try? await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(refused)
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(await eventually { pids.values.allSatisfy(processIsGone) })
        #expect(gateway.livePolicy() == nil)
        await gateway.stop()
        #expect(fake.stopped.all.count == 1)
    }

    // MARK: The run's reader

    @Test func eventAndCaptureFramesFromTheProxyReachTheSink() async throws {
        let fake = try FakeGateway()
        try fake.setRecords(
            .proxy,
            [recordJSON("event", eventBody), recordJSON("capture", captureBody)], late: true)
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        try fake.release()
        #expect(await eventually { fake.records.all.count == 2 })
        let kinds = fake.records.all.map { "\($0.helper.name) \($0.message.typeName)" }
        #expect(kinds == ["av-proxy event", "av-proxy capture"])
        guard case .event(let event) = fake.records.all[0].message,
            case .capture(let capture) = fake.records.all[1].message
        else {
            Issue.record("wrong records")
            return
        }
        #expect(event.summary == "hi" && capture.data == [0x78] && capture.last)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(fake.stopped.all.isEmpty)
        await gateway.stop()
    }

    /// Security negative test: the same frames from the netstack or the injector are refused and
    /// stop the gateway; nothing reaches the sink.
    @Test(arguments: [GatewayHelper.netstack, .injector])
    func theSameFramesFromAnotherHelperAreRefused(helper: GatewayHelper) async throws {
        for body in [("event", eventBody), ("capture", captureBody)] {
            let fake = try FakeGateway()
            try fake.setRecords(helper, [recordJSON(body.0, body.1)], late: true)
            let (gateway, vm) = try await fake.start()
            defer { close(vm) }
            try fake.release()
            #expect(await eventually { fake.stopped.all.count == 1 }, "\(helper.name) \(body.0)")
            #expect(fake.stopped.all.first?.contains("refused") == true)
            #expect(fake.records.all.isEmpty)
            await gateway.stop()
        }
    }

    // MARK: The agent's rules go with the mode

    private static let plain = [
        GatewayRule(
            id: "anthropic-messages", host: "api.anthropic.com", port: 443, methods: ["POST"],
            paths: ["/v1/messages"], credential: "anthropic", schema: "anthropic-messages"),
        GatewayRule(
            id: "anthropic-count-tokens", host: "api.anthropic.com", port: 443, methods: ["POST"],
            paths: ["/v1/messages/count_tokens"], credential: "anthropic",
            schema: "anthropic-count-tokens"),
    ]
    /// What `AgentRules.opened` makes of `plain`: the same ids in the same order.
    private static let opened = plain.map { rule -> GatewayRule in
        var open = rule
        open.methods = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
        open.paths = []
        open.schema = nil
        return open
    }

    private func credential() throws -> GatewayCredential {
        GatewayCredential(
            slot: "anthropic", header: "x-api-key",
            placeholder: "avx_ph_anthropic_0123456789abcdef", secret: try Secret(text: secretMarker)
        )
    }

    @Test func aSwitchSendsTheAgentRulesOfTheNewModeAndReplacesThemByID() async throws {
        let fake = try FakeGateway()
        let modes = GatewayModeRules(allowlist: Self.plain, open: Self.opened)
        let plan = fake.plan(
            credentials: [try credential()], rules: Self.opened, mode: .open, modeRules: modes)
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        #expect(try gateway.push(setMode: .allowlist) == .open)
        let narrowed = try #require(gateway.livePolicy())
        #expect(narrowed.mode == .allowlist)
        #expect(narrowed.rules.map(\.rule) == Self.plain)
        #expect(narrowed.rules.allSatisfy { !$0.addedDuringRun && !$0.removable })
        #expect(try gateway.push(setMode: .open) == .allowlist)
        // The open, allowlist, open round trip leaves the state copy as it was at the start.
        let back = try #require(gateway.livePolicy())
        #expect(back.mode == .open && back.rules.map(\.rule) == Self.opened)
        // Both sets hold the same ids, so a switch sends only ids the start frame held.
        let startIDs = plan.start.policy.rules.map(\.id)
        #expect(startIDs == Self.plain.map(\.id) && Self.opened.map(\.id) == startIDs)
        await gateway.stop()

        let start = GatewayControl.start(plan.start)
        let expected = try controlBytes([
            start, .setMode(mode: .allowlist, agentRules: Self.plain),
            .setMode(mode: .open, agentRules: Self.opened), .stop(reason: nil),
        ])
        #expect(fake.contents(.proxy, "control") == expected)
        let injector = try controlBytes([
            .injectorConfig(plan.injectorConfig), start,
            .setMode(mode: .allowlist, agentRules: Self.plain),
            .setMode(mode: .open, agentRules: Self.opened), .stop(reason: nil),
        ])
        #expect(fake.contents(.injector, "control") == injector)
        // The rules are in the frame, with their schema and path limits.
        let text = String(decoding: fake.contents(.proxy, "control"), as: UTF8.self)
        #expect(text.contains(#""agentRules":[{"id":"anthropic-messages""#))
        #expect(text.contains("/v1/messages/count_tokens"))
        #expect(!text.contains(secretMarker))
    }

    /// Security negative test: a rule of the agent that names a bad host never goes out.
    @Test func aBadAgentRuleIsRefusedBeforeAnythingIsSent() async throws {
        let fake = try FakeGateway()
        let bad = GatewayModeRules(
            allowlist: [GatewayRule(id: "x", host: "Not A Host")], open: [])
        let (gateway, vm) = try await fake.start(fake.plan(modeRules: bad))
        defer { close(vm) }
        #expect(throws: AviaryError.self) { try gateway.push(setMode: .allowlist) }
        #expect(try #require(gateway.livePolicy()).mode == .allowlist)
        await gateway.stop()
        #expect(
            !String(decoding: fake.contents(.proxy, "control"), as: UTF8.self).contains("set-mode"))
        #expect(
            throws: GatewayWireError.self,
            performing: {
                try GatewayWire.frame(
                    .setMode(
                        mode: .open,
                        agentRules: [
                            GatewayRule(id: "a", host: "a.example"),
                            GatewayRule(id: "a", host: "b.example"),
                        ]))
            })
    }

    /// Two switches at once leave the state equal to the last mode every helper got.
    @Test func twoSwitchesAtOnceEndInTheModeEveryHelperGotLast() async throws {
        for _ in 0..<5 {
            let fake = try FakeGateway()
            let modes = GatewayModeRules(allowlist: Self.plain, open: Self.opened)
            let (gateway, vm) = try await fake.start(
                fake.plan(credentials: [try credential()], rules: Self.plain, modeRules: modes))
            defer { close(vm) }
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<2 {
                    group.addTask {
                        for round in 0..<10 {
                            _ = try? gateway.push(
                                setMode: (round + index) % 2 == 0 ? .open : .allowlist)
                        }
                    }
                }
            }
            let final = try #require(gateway.livePolicy()).mode
            await gateway.stop()
            func last(_ helper: GatewayHelper) -> String? {
                let text = String(decoding: fake.contents(helper, "control"), as: UTF8.self)
                let marker = #""type":"set-mode","body":{"mode":""#
                guard let range = text.range(of: marker, options: .backwards) else { return nil }
                return String(text[range.upperBound...].prefix(while: { $0 != "\"" }))
            }
            for helper in GatewayHelper.allCases { #expect(last(helper) == final.rawValue) }
        }
    }

    /// A switch to allowlist reaches the injector before the proxy, and a switch to
    /// open the proxy before the injector, so a helper that is cut off leaves the stricter state.
    @Test func aSwitchToAllowlistGoesToTheInjectorFirstAndOpenToTheProxyFirst() async throws {
        for (target, expected) in [
            (GatewayMode.allowlist, [GatewayHelper.injector, .proxy, .netstack]),
            (.open, [.proxy, .injector, .netstack]),
        ] {
            let fake = try FakeGateway()
            let seen = Collector<GatewayHelper>()
            let collecting = Mutex(false)
            var options = FakeGateway.fastOptions
            options.onControlSend = { helper in
                if collecting.withLock({ $0 }) { seen.add(helper) }
            }
            let (gateway, vm) = try await fake.start(
                fake.plan(mode: target == .open ? .allowlist : .open), options: options)
            defer { close(vm) }
            collecting.withLock { $0 = true }
            try gateway.push(setMode: target)
            collecting.withLock { $0 = false }
            #expect(seen.all == expected, "switch to \(target)")
            await gateway.stop()
        }
    }
}
