import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A run reads `features.browser`, `features.containers` and
/// `features.memory` from its frozen effective configuration. Off, the browser server is not
/// planned or allowed, the guide does not offer `docker`, and no notebook is copied and no
/// memory is proposed. Fakes only; nothing here touches a real home.
@Suite struct RunFeatureSwitchTests {
    static let managedPath = "/etc/claude-code/managed-settings.d/50-aviary-run.json"
    static let context = AgentDefinition.Context(
        mcpArgs: ["--strict-mcp-config", "--mcp-config={file}"], managedSettings: managedPath)

    final class Counts: Sendable {
        let notebook = Mutex(0)
        let offer = Mutex(0)
    }

    struct Seen {
        let configure: ConfigureRun
        let notebookCalls: Int
        let offerCalls: Int

        /// Every byte the guest gets as text: the files and the command line.
        var text: String {
            (configure.homeFiles.map(\.data) + configure.systemFiles.map(\.data))
                .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
                + configure.argv.joined(separator: " ")
        }
    }

    /// One run on a guest that has every feature, saved and ended, with `features` as given.
    private func run(
        features: [String: RecordJSON], guestProtocol: Int = GuestProtocol.firstBrowserProtocol
    ) async throws -> Seen {
        let counts = Counts()
        let w = World(
            persist: RunStateTests.persist, context: Self.context,
            mcpFolder: "/nonexistent-aviary-test",
            memoryNotebook: { _, _ in
                counts.notebook.withLock { $0 += 1 }
                return (("## MEMORY.md\n\nuse pnpm\n", false), nil)
            },
            memoryOffer: { _, _, _ in
                counts.offer.withLock { $0 += 1 }
                return []
            })
        let effective: RecordJSON =
            features.isEmpty ? .object([:]) : .object(["features": .object(features)])
        w.config.set(FrozenRunConfig(effectiveConfig: effective, configHash: "h", mcpAllow: []))
        w.images.decide(.boot(RunMemoryCopyTests.baseImage, warning: nil))
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = guestProtocol }
            }
        }
        _ = try await RunStateTests.runAndSave(w, "saved")
        let sent = try #require(w.vms.firstChannels).sent
        var configure: ConfigureRun?
        for message in sent { if case .configureRun(let run) = message { configure = run } }
        return Seen(
            configure: try #require(configure),
            notebookCalls: counts.notebook.withLock { $0 },
            offerCalls: counts.offer.withLock { $0 })
    }

    /// Fixed point and control: with no `features` key every feature reaches the run.
    @Test func withNoKeyEveryFeatureIsThere() async throws {
        let seen = try await run(features: [:])
        #expect(seen.text.contains(BrowserMcp.serverName))
        #expect(seen.text.contains("docker compose"))
        #expect(
            seen.configure.systemFiles.contains { $0.path == RunMemoryCopy.claudeNotebookPath })
        #expect(seen.notebookCalls == 1)
        #expect(seen.offerCalls == 1)
    }

    /// Security negative test: `features.browser: false` puts no `aviary-browser`
    /// server in the MCP file, the managed allow list or the guide.
    @Test func browserOffGivesTheAgentNoBrowser() async throws {
        let seen = try await run(features: ["browser": .bool(false)])
        #expect(!seen.text.contains(BrowserMcp.serverName))
        #expect(seen.text.contains("docker compose"))
    }

    /// Security negative test: `features.containers: false` leaves `docker` out of
    /// the guide.
    @Test func containersOffAreNotOffered() async throws {
        let seen = try await run(
            features: ["containers": .bool(false)],
            guestProtocol: GuestProtocol.firstContainersOffProtocol)
        #expect(!seen.text.contains("docker"))
        #expect(seen.text.contains(BrowserMcp.serverName))
    }

    /// Security negative test: `features.containers: false` sends
    /// `containersOff` to a guest that has it, so the guest leaves out Podman.
    @Test func containersOffReachTheGuest() async throws {
        let protocol14 = GuestProtocol.firstContainersOffProtocol
        let off = try await run(features: ["containers": .bool(false)], guestProtocol: protocol14)
        #expect(off.configure.containersOff)
        let on = try await run(features: [:], guestProtocol: protocol14)
        #expect(!on.configure.containersOff)
        let forcedOn = try await run(
            features: ["containers": .bool(true)], guestProtocol: protocol14)
        #expect(!forcedOn.configure.containersOff)
    }

    /// Security negative test (fail closed): an older guest would keep Podman
    /// usable, so a run with containers off does not start on it and gets no `configureRun`.
    @Test func containersOffRefuseAnOlderGuest() async throws {
        let w = world(
            features: ["containers": .bool(false)],
            guestProtocol: GuestProtocol.firstContainersOffProtocol - 1)
        await #expect(
            throws: AviaryError(.invalidState, message: RunCoordinator.noContainersOffMessage)
        ) { _ = try await w.startRunning() }
        let sent = w.vms.firstChannels?.sent ?? []
        #expect(!sent.contains { if case .configureRun = $0 { true } else { false } })
        #expect(RunCoordinator.noContainersOffMessage.contains("aviary image build"))
    }

    /// Control: an older guest with containers on still starts.
    @Test func containersOnStartOnAnOlderGuest() async throws {
        let seen = try await run(
            features: [:], guestProtocol: GuestProtocol.firstContainersOffProtocol - 1)
        #expect(!seen.configure.containersOff)
    }

    /// A world whose guest says `guestProtocol` and whose run has `features` as given.
    private func world(features: [String: RecordJSON], guestProtocol: Int) -> World {
        let w = World(persist: RunStateTests.persist, context: Self.context)
        w.config.set(
            FrozenRunConfig(
                effectiveConfig: .object(["features": .object(features)]), configHash: "h",
                mcpAllow: []))
        w.images.decide(.boot(RunMemoryCopyTests.baseImage, warning: nil))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = guestProtocol } }
        }
        return w
    }

    /// Security negative test: `features.memory: false` copies no notebook and
    /// proposes nothing at the end.
    @Test func memoryOffCopiesAndProposesNothing() async throws {
        let seen = try await run(features: ["memory": .bool(false)])
        #expect(
            !seen.configure.systemFiles.contains { $0.path == RunMemoryCopy.claudeNotebookPath })
        #expect(seen.notebookCalls == 0)
        #expect(seen.offerCalls == 0)
    }
}
