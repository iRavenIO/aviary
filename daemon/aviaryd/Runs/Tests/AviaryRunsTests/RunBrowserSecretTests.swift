import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryTelemetry
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Secret typing on the coordinator. The real value goes only to the gateway push (no Keychain item); never to the guest, the daemon's log or a trace step. A host made in the VM
/// keeps nothing; a run that is not running is refused; a sign-in answer's password must be a
/// fake the secret path made.
final class BrowserSecretPushes: Sendable {
    let list = Mutex<[(GatewayBrowserSecret, RunID)]>([])
}

@Suite(.serialized) struct RunBrowserSecretTests {
    static let real = "Hunter2!realpw"
    static let fake = "Abcdef3-abcdef"

    private func world(
        _ pushes: BrowserSecretPushes, _ store: MemoryBrowserSecretStore
    ) -> World {
        let w = World(
            gateways: NoRunGateways(onBrowserSecret: { item, run in
                pushes.list.withLock { $0.append((item, run)) }
            }),
            browserSecrets: store)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.firstBrowserProtocol }
                channels.browserListening.withLock { $0 = true }
            }
        }
        return w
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

    /// The guest's end of the browser connection, once the daemon has opened it.
    private func guest(_ w: World) async throws -> Int32 {
        _ = await until { (w.vms.firstChannels?.browserGuests.withLock { $0.count } ?? 0) > 0 }
        return try #require(w.vms.firstChannels?.browserGuests.withLock { $0.first })
    }

    private func send(_ guest: Int32, _ json: String) throws {
        let bytes = try Frame(type: BrowserFrameType.json, payload: Array(json.utf8)).encoded()
        let written = bytes.withUnsafeBytes { Darwin.write(guest, $0.baseAddress, bytes.count) }
        #expect(written == bytes.count)
    }

    private func tabs(_ guest: Int32, _ url: String) throws {
        try send(
            guest,
            #"{"type":"browserTabs","tabs":[{"id":"T1","title":"","url":""#
                + url + #"","loading":false,"openerId":""}],"agentTarget":"T1","viewed":"T1"}"#)
    }

    private func secret(
        _ c: RunCoordinator, _ id: RunID, host: String, user: String = "", fake: String = fake,
        target: String = "T1"
    ) async -> AviaryError? {
        await code {
            try await c.browserSecret(
                runId: id, host: host, user: user, fake: fake,
                secret: try Secret(text: Self.real), target: target)
        }
    }

    @Test func aSecretIsKeptAndPushedButNeverShown() async throws {
        let pushes = BrowserSecretPushes()
        let store = MemoryBrowserSecretStore()
        let w = world(pushes, store)
        let id = try await w.startRunning(browserScope: "run").runId
        let c = w.coordinator
        let g = try await guest(w)
        try tabs(g, "https://www.example.com/login")
        try send(
            g,
            #"{"type":"browserAuth","target":"T1","id":"a1","host":"intranet.example.com","realm":"Staff","scheme":"basic"}"#
        )
        #expect(await until { (try? await c.browserState(runId: id))?.auth?.id == "a1" })
        #expect(await until { (try? await c.browserState(runId: id))?.tabs.count == 1 })

        // Negative: a page made in the VM keeps nothing and pushes nothing.
        for host in ["localhost", "app.localhost", "127.0.0.1", "[::1]", "127.1", "0"] {
            #expect(await secret(c, id, host: host) != nil, "\(host)")
        }
        #expect(store.saved.isEmpty && pushes.list.withLock { $0.isEmpty })

        // Negative: an unknown run is refused, and nothing is kept.
        let other = RunID(ulid: ULID(value: 12345))
        #expect(await secret(c, other, host: "www.example.com") != nil)
        // Negative: a fake that is not the shape of the secret is refused.
        let badFake = await secret(c, id, host: "www.example.com", fake: Self.real)
        #expect(badFake != nil && badFake?.message.contains("Hunter2") == false)
        // Negative: the tab is not on that host (any more), or there is no such
        // tab; a sign-in for a host whose request does not wait; a page password with a user.
        #expect(await secret(c, id, host: "evil.example")?.message.contains("left") == true)
        #expect(await secret(c, id, host: "www.example.com", target: "T9") != nil)
        #expect(await secret(c, id, host: "evil.example", user: "kim", target: "") != nil)
        #expect(await secret(c, id, host: "www.example.com", user: "kim") != nil)
        #expect(store.saved.isEmpty && pushes.list.withLock { $0.isEmpty })

        // A sign-in answer with a password the secret path did not make is refused.
        let early = await code {
            try await c.browserAuthAnswer(
                runId: id,
                answer: BrowserAuthAnswer(id: "a1", cancel: false, user: "kim", password: Self.fake)
            )
        }
        #expect(early?.message.contains("secret typing") == true)

        // A page's password: bound to the tab's host, no user, not for Basic.
        #expect(await secret(c, id, host: "WWW.Example.com") == nil)
        // Negative: a typed password is never kept, since no later run uses it.
        #expect(store.saved.isEmpty)
        let scope = BrowserSecretHosts.runScope(id)
        let pushed = try #require(pushes.list.withLock { $0.first })
        #expect(pushed.1 == id && pushed.0.site == "www.example.com" && pushed.0.fake == Self.fake)
        #expect(pushed.0.scope == scope && !pushed.0.basic && pushed.0.user.isEmpty)
        #expect(!String(describing: pushed.0).contains("Hunter2"))
        // A page's fake is not taken as a sign-in password.
        #expect(
            await code {
                try await c.browserAuthAnswer(
                    runId: id,
                    answer: BrowserAuthAnswer(
                        id: "a1", cancel: false, user: "kim", password: Self.fake))
            }?.message.contains("secret typing") == true)

        // The sign-in sheet's password: bound to the waiting request's host, with its user.
        let signInFake = "Qwerty3-qwerty"
        #expect(
            await secret(
                c, id, host: "intranet.example.com", user: "kim", fake: signInFake, target: "")
                == nil)
        let basic = try #require(pushes.list.withLock { $0.last })
        #expect(basic.0.basic && basic.0.user == "kim" && basic.0.site == "intranet.example.com")
        #expect(store.saved.isEmpty)

        // The trace step names the host only; the log holds neither value.
        #expect(
            await until { w.records.browserEvents.withLock { $0.count } >= 2 })
        let events = w.records.browserEvents.withLock { $0 }
        let steps = events.compactMap(BrowserStep.init(event:))
        #expect(steps.map(\.method) == ["secret typed", "secret typed"])
        #expect(steps.map(\.detail) == ["www.example.com", "intranet.example.com"])
        let all = String(describing: events.map(\.attrs)) + w.daemonLogLines.joined()
        for secret in ["Hunter2", Self.fake, signInFake, "kim"] {
            #expect(!all.contains(secret), "\(secret)")
        }
        Darwin.close(g)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// A password typed in the page, one binding per keystroke under a
    /// field id. The trace names the host once per field; no step, log line or push printout
    /// holds a value; a drop is taken after the page left; a field on a sign-in is refused.
    @Test func fieldBindingsRecordOneStepAndDropAfterThePageLeft() async throws {
        let pushes = BrowserSecretPushes()
        let w = world(pushes, MemoryBrowserSecretStore())
        let id = try await w.startRunning(browserScope: "run").runId
        let c = w.coordinator
        let g = try await guest(w)
        try tabs(g, "https://www.example.com/login")
        #expect(await until { (try? await c.browserState(runId: id))?.tabs.count == 1 })
        let reals = ["Hunter2!", "Hunter2!r", "Hunter2!re"]
        let fakes = ["Abcdef3-", "Abcdef3-a", "Abcdef3-ab"]
        for (real, fake) in zip(reals, fakes) {
            let e = await code {
                try await c.browserSecret(
                    runId: id, host: "www.example.com", user: "", fake: fake,
                    secret: try Secret(text: real), target: "T1", field: "f1")
            }
            #expect(e == nil)
        }
        // Negative: a field on the HTTP sign-in path is refused.
        let basic = await code {
            try await c.browserSecret(
                runId: id, host: "www.example.com", user: "kim", fake: fakes[0],
                secret: try Secret(text: reals[0]), target: "", field: "f1")
        }
        #expect(basic != nil)
        try tabs(g, "https://evil.example/")
        #expect(
            await until {
                (try? await c.browserState(runId: id))?.tabs.first?.url == "https://evil.example/"
            })
        // A drop is taken after the page left; a new binding for the old host is not.
        let drop = await code {
            try await c.browserSecret(
                runId: id, host: "www.example.com", user: "", fake: "",
                secret: try Secret(text: "-"), target: "T1", field: "f1", drop: true)
        }
        #expect(drop == nil)
        let late = await code {
            try await c.browserSecret(
                runId: id, host: "www.example.com", user: "", fake: fakes[0],
                secret: try Secret(text: reals[0]), target: "T1", field: "f1")
        }
        #expect(late != nil && late?.message.contains("Hunter2") == false)
        let list = pushes.list.withLock { $0 }
        #expect(list.map(\.0.field) == ["f1", "f1", "f1", "f1"])
        #expect(list.map(\.0.drop) == [false, false, false, true])
        #expect(await until { w.records.browserEvents.withLock { $0.count } >= 1 })
        try await Task.sleep(for: .milliseconds(50))
        let steps = w.records.browserEvents.withLock { $0 }.compactMap(BrowserStep.init(event:))
        #expect(steps.map(\.method) == ["secret typed"])
        let all =
            String(describing: w.records.browserEvents.withLock { $0 }.map(\.attrs))
            + w.daemonLogLines.joined() + String(describing: list.map(\.0))
        for secret in ["Hunter2"] + fakes { #expect(!all.contains(secret), "\(secret)") }
        Darwin.close(g)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// Negative: when the gateway does not take the secret, no Keychain item is
    /// written.
    @Test func aRefusedPushKeepsNothing() async throws {
        let store = MemoryBrowserSecretStore()
        let w = World(gateways: NoRunGateways(), browserSecrets: store)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.firstBrowserProtocol }
                channels.browserListening.withLock { $0 = true }
            }
        }
        let id = try await w.startRunning().runId
        let c = w.coordinator
        let g = try await guest(w)
        try tabs(g, "https://www.example.com/login")
        #expect(await until { (try? await c.browserState(runId: id))?.tabs.count == 1 })
        #expect(await secret(c, id, host: "www.example.com") != nil)
        #expect(store.saved.isEmpty)
        #expect(w.records.browserEvents.withLock { $0.isEmpty })
        Darwin.close(g)
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test func runScopeIsAScopeID() {
        let id = RunID(ulid: ULID(value: 12345))
        let scope = BrowserSecretHosts.runScope(id)
        #expect(scope.hasPrefix("run-") && scope == scope.lowercased() && !scope.contains("_"))
        #expect(
            BrowserSecretHosts.isMadeInVM("127.1.2.3") && !BrowserSecretHosts.isMadeInVM("1.2.3.4"))
        // Every IP literal that is not public, in every form.
        for host in [
            "127.1", "0", "0x7f000001", "::ffff:127.0.0.1", "[::ffff:10.0.0.1]", "192.168.64.5",
            "10.0.2.2", "172.16.0.1", "169.254.1.1", "100.64.0.1", "fd00::1", "fe80::1", "::",
        ] {
            #expect(BrowserSecretHosts.isMadeInVM(host), "\(host)")
        }
        for host in ["8.8.8.8", "2606:4700::1", "example.com", "1.example.com"] {
            #expect(!BrowserSecretHosts.isMadeInVM(host), "\(host)")
        }
    }
}
