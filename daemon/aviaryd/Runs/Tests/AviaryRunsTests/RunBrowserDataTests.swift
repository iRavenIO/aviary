import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The data swap on the coordinator: it fails closed, a run's scope is fixed at
/// its start, and the run scope goes with the run's deletion, not its end. Temporary
/// folders and memory stores only.
@Suite(.serialized, .ownThreads) struct RunBrowserDataTests {
    final class Pushes: Sendable {
        let frames = Mutex<[GatewayBrowserCookies]>([])
    }

    private func world(
        _ gateways: NoRunGateways, data: BrowserData, secrets: MemoryBrowserSecretStore
    )
        -> World
    {
        let w = World(gateways: gateways, browserSecrets: secrets, browserData: data)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.firstBrowserProtocol }
                channels.browserListening.withLock { $0 = true }
            }
        }
        return w
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-run-browser-\(UUID().uuidString)/browser", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// What the daemon wrote to the guest's browser connection so far.
    private func guestBytes(_ w: World) async -> String {
        _ = await until { (w.vms.firstChannels?.browserGuests.withLock { $0.count } ?? 0) > 0 }
        guard let fd = w.vms.firstChannels?.browserGuests.withLock({ $0.first }) else { return "" }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var out: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<50 {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 { out += buf[0..<n] } else { try? await Task.sleep(for: .milliseconds(10)) }
            if String(decoding: out, as: UTF8.self).contains("browserProfile") { break }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Negative: the sign-ins cannot be handed to the gateway, so the browser is
    /// off: the guest gets `off` and no restore, the trace says why, and the run's stop keeps
    /// no profile. The swap is still asked to switch on.
    @Test func aFailedHandOverTurnsTheBrowserOff() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        // No `onBrowserCookies`: every push is refused.
        let w = world(NoRunGateways(), data: data, secrets: secrets)
        let id = try await w.startRunning().runId
        let sent = await guestBytes(w)
        #expect(sent.contains(#""action":"off""#), "\(sent.suffix(400))")
        #expect(!sent.contains(#""action":"restore""#))
        #expect(
            await until {
                w.records.browserGaps.withLock { $0.contains { $0.contains("The browser is off") } }
            })
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(!w.daemonLogLines.joined().contains("profile was not saved"))
        let scope = BrowserSecretHosts.runScope(id)
        #expect(try !data.hasProfile(scope))
    }

    /// The hand-over works: the swap is on for the run scope and the guest gets the restore.
    /// The scope is then fixed: a change during the run is refused.
    @Test func theScopeIsFixedAtTheStart() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let pushes = Pushes()
        let gateways = NoRunGateways(onBrowserCookies: { frames, _ in
            pushes.frames.withLock { $0 += frames }
        })
        let w = world(gateways, data: data, secrets: secrets)
        let id = try await w.startRunning(browserScope: "run").runId
        let sent = await guestBytes(w)
        #expect(sent.contains(#""action":"restore""#))
        let first = try #require(pushes.frames.withLock { $0.first })
        #expect(first.run && first.scope == BrowserSecretHosts.runScope(id))
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.setBrowserScope(id, .all)
        }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// The scope in the start request decides the scope the gateway gets; a text that is
    /// not run, project or all is refused before a run exists.
    @Test(arguments: ["project", "all", "run"]) func theStartRequestChoosesTheScope(
        choice: String
    ) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let pushes = Pushes()
        let gateways = NoRunGateways(onBrowserCookies: { frames, _ in
            pushes.frames.withLock { $0 += frames }
        })
        let w = world(gateways, data: data, secrets: secrets)
        let id = try await w.startRunning(browserScope: choice).runId
        let first = try #require(pushes.frames.withLock { $0.first })
        switch choice {
        case "project": #expect(first.scope.hasPrefix("project-") && first.scope.count == 24)
        case "all": #expect(first.scope == "all")
        default: #expect(first.scope == BrowserSecretHosts.runScope(id))
        }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func aStartWithAnotherScopeTextIsRefused() async throws {
        let w = world(
            NoRunGateways(onBrowserCookies: { _, _ in }),
            data: BrowserData(
                root: try folder(), keys: MemoryBrowserDataKeyStore(),
                secrets: MemoryBrowserSecretStore()), secrets: MemoryBrowserSecretStore())
        await #expect(throws: AviaryError.self) {
            _ = try await w.startRunning(browserScope: "everyone")
        }
        #expect(w.onlyRun == nil)
    }

    /// The list gives scopes and sites and saves the time; a site is removed alone.
    @Test func theListAndTheRemovalOfASite() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let w = world(NoRunGateways(onBrowserCookies: { _, _ in }), data: data, secrets: secrets)
        try data.keep(
            GatewayBrowserCookieSeen(
                scope: "all",
                cookie: GatewayBrowserCookie(
                    site: "example.com", host: "www.example.com", name: "sid",
                    placeholder: "avs_" + String(repeating: "Ab1", count: 10) + "Xy",
                    value: try Secret(text: "SessReal-0123456789"), attrs: "Path=/")),
            runScope: "all", generation: 0)
        try secrets.save(
            scope: "all", site: "other.org", user: "", secret: Secret(text: "Password-1"))
        let list = try await w.coordinator.browserSignInList(
            keep: BrowserKeepTimes(projectDays: 30, allDays: 7))
        #expect(list.keep == BrowserKeepTimes(projectDays: 30, allDays: 7))
        #expect(Set(list.entries.map(\.site)) == ["example.com", "other.org"])
        #expect(list.entries.allSatisfy { $0.kind == "all" })
        #expect(
            try await w.coordinator.removeBrowserSignIns(scope: "all", site: "example.com") == 1)
        #expect(
            try await w.coordinator.browserSignInList(keep: nil).entries.map(\.site) == [
                "other.org"
            ])
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.browserSignInList(keep: BrowserKeepTimes(projectDays: 5))
        }
        _ = try await w.coordinator.removeBrowserSignIns(scope: "all")
        #expect(try await w.coordinator.browserSignInList(keep: nil).entries.isEmpty)
    }

    /// Negative: removing sign-ins reaches every running run of the scope
    /// with `clear-browser-scope`, even when the store held nothing (cookies the run's gateway
    /// still had in its queue); a site removal names the site. A gateway that does not take
    /// the clear makes the removal fail and name the run.
    @Test func removingSignInsClearsRunningRuns() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let clears = Mutex<[(GatewayBrowserClear, RunID)]>([])
        let w = world(
            NoRunGateways(
                onBrowserCookies: { _, _ in },
                onClearBrowserScope: { clear, run in clears.withLock { $0.append((clear, run)) } }),
            data: data, secrets: secrets)
        let id = try await w.startRunning(browserScope: "all").runId
        #expect(try await w.coordinator.removeBrowserSignIns(scope: "all") == 0)
        #expect(
            try await w.coordinator.removeBrowserSignIns(scope: "all", site: "example.com") == 0)
        _ = try await w.coordinator.removeBrowserSignIns(scope: "project-0123456789abcdef")
        let got = clears.withLock { $0 }
        #expect(got.count == 2)
        #expect(got.allSatisfy { $0.1 == id })
        #expect(got.first?.0 == GatewayBrowserClear(scope: "all"))
        #expect(got.last?.0 == GatewayBrowserClear(scope: "all", sites: ["example.com"]))
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// Negative: a run whose gateway refuses the clear is named in the error.
    @Test func aClearThatFailsNamesTheRun() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let w = world(NoRunGateways(onBrowserCookies: { _, _ in }), data: data, secrets: secrets)
        let id = try await w.startRunning(browserScope: "all").runId
        do {
            _ = try await w.coordinator.removeBrowserSignIns(scope: "all")
            Issue.record("a clear no gateway took was reported as done")
        } catch {
            #expect(error.message.contains(id.rawValue))
        }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func dropFakesKeepsOtherSites() {
        var fakes: [String: String]? = ["f1": "www.example.com", "f2": "example.org"]
        RunCoordinator.dropFakes(&fakes, site: "example.com")
        #expect(fakes == ["f2": "example.org"])
        RunCoordinator.dropFakes(&fakes, site: nil)
        #expect(fakes == nil)
    }

    /// The run scope ends with the run's deletion, not its end: its Keychain passwords and
    /// cookies stay after the end and go when the run is deleted; other scopes stay.
    @Test func theRunScopeGoesWithTheDeletion() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let secrets = MemoryBrowserSecretStore()
        let data = BrowserData(root: root, keys: MemoryBrowserDataKeyStore(), secrets: secrets)
        let w = world(NoRunGateways(onBrowserCookies: { _, _ in }), data: data, secrets: secrets)
        let id = try await w.startRunning().runId
        let scope = BrowserSecretHosts.runScope(id)
        try secrets.save(
            scope: scope, site: "www.example.com", user: "", secret: Secret(text: "Password-1"))
        try secrets.save(
            scope: "all", site: "www.example.com", user: "", secret: Secret(text: "Password-2"))
        w.agentExits()
        _ = await w.coordinator.end(of: id)
        #expect(try secrets.items().contains { $0.scope == scope })
        await w.coordinator.runDeleted(id)
        #expect(try secrets.items().allSatisfy { $0.scope != scope })
        #expect(try secrets.items().contains { $0.scope == "all" })
    }
}
