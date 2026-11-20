import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import Synchronization
import Testing
import Virtualization

@testable import AviaryImages

// The driver through the real VM manager (task 16): a driver factory with no VM behind it and a
// guest that speaks the control protocol over a socket pair. It shows the adapter works end to
// end and checks MC-2 on the configuration object the VM manager built for the build VM.

/// The guest end of one control connection: says hello and answers the build messages.
private final class ProtocolGuest: Sendable {
    private let fd: Int32
    private let received = Mutex<[HostControlMessage]>([])

    init(fd: Int32, onPoweroff: @escaping @Sendable () -> Void) {
        self.fd = fd
        let hello = GuestControlMessage.hello(
            GuestHello(
                protocolNumber: GuestProtocol.current, guestVersion: "0.1.0",
                os: "Ubuntu 24.04 LTS", bootTime: 1, imageId: ""))
        Self.write(hello, to: fd)
        DispatchQueue.global().async { [self] in
            var decoder = FrameDecoder()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let got = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if got < 0, errno == EINTR { continue }
                if got <= 0 { break }
                var input = buffer[0..<got]
                while let frame = try? decoder.next(from: &input) {
                    guard let message = try? HostControlMessage.decode(frame: frame) else {
                        continue
                    }
                    received.withLock { $0.append(message) }
                    switch message {
                    case .configureBuild:
                        Self.write(.ready, to: fd)
                    case .provisionStep(let step):
                        Self.write(
                            .stepResult(StepResult(index: step.index, exitCode: 0, durationMs: 3)),
                            to: fd)
                    case .collectManifest:
                        Self.write(
                            .manifest(
                                GuestManifest(
                                    packages: [ManifestEntry(name: "git", version: "1:2.43.0")],
                                    runtimeVersions: [], setuidFiles: ["/usr/bin/su"])),
                            to: fd)
                    case .cleanImage:
                        Self.write(.status(GuestStatus(state: "cleaned")), to: fd)
                    case .poweroff:
                        onPoweroff()
                    }
                }
            }
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    var messages: [HostControlMessage] { received.withLock { $0 } }

    private static func write(_ message: GuestControlMessage, to fd: Int32) {
        guard let bytes = try? message.frame().encoded() else { return }
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}

private final class ProtocolConnector: GuestConnector {
    private let onPoweroff: @Sendable () -> Void
    private let guests = Mutex<[ProtocolGuest]>([])

    init(onPoweroff: @escaping @Sendable () -> Void) {
        self.onPoweroff = onPoweroff
    }

    var received: [HostControlMessage] { guests.withLock { $0.flatMap(\.messages) } }

    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        guard port == .control else {
            throw AviaryError(.invalidState, message: "The test guest does not listen there.")
        }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        let guest = ProtocolGuest(fd: fds[1], onPoweroff: onPoweroff)
        guests.withLock { $0.append(guest) }
        return FileDescriptorConnection(adopting: fds[0])
    }
}

private final class ProtocolDriver: VMDriver {
    let fake: ProtocolConnector
    var connector: any GuestConnector { fake }
    private let onStop: @Sendable (VMDriverStop) -> Void
    private let stops = Mutex(0)

    init(onStop: @escaping @Sendable (VMDriverStop) -> Void) {
        self.onStop = onStop
        fake = ProtocolConnector(onPoweroff: { onStop(.guestStopped) })
    }

    var stopCalls: Int { stops.withLock { $0 } }

    func start() async throws(AviaryError) {}

    func stop() async throws(AviaryError) {
        stops.withLock { $0 += 1 }
        onStop(.forced)
    }

    func pause() async throws(AviaryError) {}
    func resume() async throws(AviaryError) {}
}

/// What the configuration of each VM held.
private struct SeenConfiguration: Sendable {
    var role: LinuxVMRole
    var fileSystemDevices: Int
    var storageDevices: Int
    var networkDevices: Int
}

private final class ProtocolDriverFactory: VMDriverFactory {
    private let seen = Mutex<[SeenConfiguration]>([])
    private let drivers = Mutex<[ProtocolDriver]>([])

    var configurations: [SeenConfiguration] { seen.withLock { $0 } }
    var all: [ProtocolDriver] { drivers.withLock { $0 } }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        let config = configuration.configuration
        seen.withLock {
            $0.append(
                SeenConfiguration(
                    role: configuration.expectation.role,
                    fileSystemDevices: config.directorySharingDevices.count,
                    storageDevices: config.storageDevices.count,
                    networkDevices: config.networkDevices.count))
        }
        let driver = ProtocolDriver(onStop: onStop)
        drivers.withLock { $0.append(driver) }
        return driver
    }
}

@Suite(.timeLimit(.minutes(1))) struct BuildDriverVMManagerTests {
    @Test func aBuildThroughTheVMManagerHasNoShareAndSeals() async throws {
        let h = try await BuildHarness()
        let factory = ProtocolDriverFactory()
        let manager = VMManager(
            folder: h.folder, records: DatabaseVMRecords(database: h.database),
            driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 * gib), freeBytes: { 50 * gib })
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: VMManagerBuildHost(manager: manager),
            freeBytes: h.free.function)
        let builder = GoldenImageBuilder(driver: driver, guest: h.guest)
        // image.rosetta is set, and a build VM still gets no share (MC-2, plan section 1).
        var image = try BuildHarness.image()
        image.rosetta = true

        let outcome = try await builder.build(h.request(image: image))
        guard case .built(let built) = outcome else {
            Issue.record("Expected a build, got \(outcome)")
            await h.remove()
            return
        }
        #expect(built.outcome == .built, "\(built.message ?? "")")
        let configuration = try #require(factory.configurations.first)
        #expect(configuration.role == .goldenBuild)
        #expect(configuration.fileSystemDevices == 0, "MC-2: a build VM has no share")
        #expect(configuration.storageDevices == 1, "no seed for a Golden Image build")
        #expect(configuration.networkDevices == 1)

        let received = try #require(factory.all.first).fake.received
        #expect(received.count == 9)
        if case .configureBuild(let configure) = received.first {
            #expect(configure.caCertificate.isEmpty)
            #expect(configure.environment.isEmpty)
        } else {
            Issue.record("configureBuild comes first")
        }
        #expect(received.last == .poweroff)
        #expect(try #require(factory.all.first).stopCalls == 0, "the guest powered off cleanly")
        #expect(await manager.runningVMs.isEmpty)

        let version = try #require(built.image)
        let manifest = try ImageManifest.read(
            fromFolder: try ImageStore(folder: h.folder).versionFolder(of: version))
        #expect(manifest.packages.installed.map(\.name) == ["git"])
        #expect(manifest.setuid.map(\.path) == ["/usr/bin/su"])
        let vms = try await h.database.read { db in try db.vms(in: .stopped) }
        #expect(vms.count == 1)
        #expect(vms.first?.kind == .build)
        #expect(vms.first?.buildId == built.buildId.rawValue)
        #expect(h.children(h.folder.vms).isEmpty, "the VM manager deleted the VM's folder")
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }
}
