import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// Amendment C66, tier 2: `permissionMode` exists from guest protocol 8 on. A guest that said
/// it speaks an older protocol cannot send it; one of protocol 8 passes it on to the run.
@Suite("Guest permission mode") struct GuestPermissionModeTests {
    private func send(protocolNumber: Int, kind: GuestVMKind = .run) async throws
        -> (refusal: String?, inbound: GuestControlMessage?)
    {
        let connector = TestConnector()
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: Recorder().handlers, kind: kind)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: protocolNumber)))
        _ = try await channels.waitForHello()
        try guest.send(.permissionMode(.plan))
        if protocolNumber < GuestProtocol.firstPermissionModeProtocol || kind != .run {
            _ = await guest.waitForEndOfStream()
            let refusal = await channels.status().refused[.control]
            await channels.close()
            return (refusal, nil)
        }
        var iterator = channels.inbound.makeAsyncIterator()
        let first = await iterator.next()
        let refusal = await channels.status().refused[.control]
        await channels.close()
        return (refusal, first)
    }

    /// Security negative test: a guest of protocol 7 or 6 that sends a mode is refused.
    @Test(arguments: [6, 7]) func anOlderGuestsModeIsRefused(_ number: Int) async throws {
        let outcome = try await send(protocolNumber: number)
        #expect(
            outcome.refusal?.contains("permissionMode from a guest of an older protocol") == true)
        #expect(outcome.inbound == nil)
    }

    /// Security negative test: a build VM has no agent and never reports a mode.
    @Test func aBuildVMsModeIsRefused() async throws {
        let outcome = try await send(protocolNumber: 8, kind: .build)
        #expect(outcome.refusal?.contains("permissionMode from a build VM") == true)
    }

    @Test func aProtocol8GuestsModeIsPassedOn() async throws {
        let outcome = try await send(protocolNumber: 8)
        #expect(outcome.refusal == nil)
        #expect(outcome.inbound == .permissionMode(.plan))
    }
}

/// Next version plan, C6: `accessRequest` exists from guest protocol 9 on, and only a run VM
/// sends it. Untrusted: the guest is run by the agent.
@Suite("Guest access request") struct GuestAccessRequestFrameTests {
    private static let request = GuestControlMessage.accessRequest(
        GuestAccessRequest(id: "req-1", kind: .host, target: "api.example.com", port: 0, reason: "")
    )

    private func send(protocolNumber: Int, kind: GuestVMKind = .run) async throws
        -> (refusal: String?, inbound: GuestControlMessage?)
    {
        let connector = TestConnector()
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: Recorder().handlers, kind: kind)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: protocolNumber)))
        _ = try await channels.waitForHello()
        try guest.send(Self.request)
        if protocolNumber < GuestProtocol.firstAccessRequestProtocol || kind != .run {
            _ = await guest.waitForEndOfStream()
            let refusal = await channels.status().refused[.control]
            await channels.close()
            return (refusal, nil)
        }
        var iterator = channels.inbound.makeAsyncIterator()
        let first = await iterator.next()
        let refusal = await channels.status().refused[.control]
        await channels.close()
        return (refusal, first)
    }

    /// Security negative test: a guest that said it speaks protocol 8 or older is refused.
    @Test(arguments: [6, 7, 8]) func anOlderGuestsRequestIsRefused(_ number: Int) async throws {
        let outcome = try await send(protocolNumber: number)
        #expect(
            outcome.refusal?.contains("accessRequest from a guest of an older protocol") == true)
        #expect(outcome.inbound == nil)
    }

    /// Security negative test: a build VM has no agent and never asks.
    @Test func aBuildVMsRequestIsRefused() async throws {
        let outcome = try await send(protocolNumber: 9, kind: .build)
        #expect(outcome.refusal?.contains("accessRequest from a build VM") == true)
    }

    @Test func aProtocol9GuestsRequestIsPassedOn() async throws {
        let outcome = try await send(protocolNumber: 9)
        #expect(outcome.refusal == nil)
        #expect(outcome.inbound == Self.request)
    }
}

/// Next version plan, K4: the container frames exist from guest protocol 10 on, and only a run
/// VM sends them. Untrusted: the guest is run by the agent.
@Suite("Guest container frames") struct GuestContainerFrameTests {
    private static let list = GuestControlMessage.containers([
        GuestContainerRow(
            id: "0123456789abcdef", name: "web", image: "nginx", ports: "", project: "",
            state: .running, exitCode: 0, startedAt: 0)
    ])

    private func send(protocolNumber: Int, kind: GuestVMKind = .run) async throws
        -> (refusal: String?, inbound: GuestControlMessage?)
    {
        let connector = TestConnector()
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: Recorder().handlers, kind: kind)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: protocolNumber)))
        _ = try await channels.waitForHello()
        try guest.send(Self.list)
        if protocolNumber < GuestProtocol.firstContainersProtocol || kind != .run {
            _ = await guest.waitForEndOfStream()
            let refusal = await channels.status().refused[.control]
            await channels.close()
            return (refusal, nil)
        }
        var iterator = channels.inbound.makeAsyncIterator()
        let first = await iterator.next()
        let refusal = await channels.status().refused[.control]
        await channels.close()
        return (refusal, first)
    }

    /// Security negative test: a guest that said it speaks protocol 9 or older is refused.
    @Test(arguments: [6, 9]) func anOlderGuestsListIsRefused(_ number: Int) async throws {
        let outcome = try await send(protocolNumber: number)
        #expect(
            outcome.refusal?.contains("containers from a guest of an older protocol") == true)
        #expect(outcome.inbound == nil)
    }

    /// Security negative test: a build VM has no agent and no containers.
    @Test func aBuildVMsListIsRefused() async throws {
        let outcome = try await send(protocolNumber: 10, kind: .build)
        #expect(outcome.refusal?.contains("containers from a build VM") == true)
    }

    @Test func aProtocol10GuestsListIsPassedOn() async throws {
        let outcome = try await send(protocolNumber: 10)
        #expect(outcome.refusal == nil)
        #expect(outcome.inbound == Self.list)
    }
}
