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

    /// With `answersSteps` false the guest takes each step and never answers, as a guest whose
    /// step hangs on the network.
    init(fd: Int32, answersSteps: Bool, onPoweroff: @escaping @Sendable () -> Void) {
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
                        guard answersSteps else { break }
                        Self.write(
                            .stepResult(StepResult(index: step.index, exitCode: 0, durationMs: 3)),
                            to: fd)
                    case .collectManifest:
                        Self.write(
                            .manifest(
                                GuestManifest(
                                    packages: [
                                        ManifestPackage(
                                            name: "git", version: "1:2.43.0",
                                            architecture: "arm64")
                                    ],
                                    runtimeVersions: [],
                                    setuidFiles: [
                                        ManifestSetuidFile(path: "/usr/bin/su", mode: "4755")
                                    ])),
                            to: fd)
                    case .cleanImage:
                        Self.write(.status(GuestStatus(state: "cleaned")), to: fd)
                    case .poweroff:
                        onPoweroff()
                    case .configureRun, .startAgent, .signal, .flush, .contextList, .contextRead,
                        .configureSession, .accessAnswer, .containerWatch, .containerLogWatch,
                        .containerAction:
                        break  // run and session messages: a build VM is never sent them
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
    private let answersSteps: Bool
    private let guests = Mutex<[ProtocolGuest]>([])

    init(answersSteps: Bool = true, onPoweroff: @escaping @Sendable () -> Void) {
        self.answersSteps = answersSteps
        self.onPoweroff = onPoweroff
    }

    var received: [HostControlMessage] { guests.withLock { $0.flatMap(\.messages) } }

    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        guard port == .control || port == .events else {
            throw AviaryError(.invalidState, message: "The test guest does not listen there.")
        }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        if port == .events {
            // The events channel is open and sends nothing: these steps print nothing. The
            // guest end is read until the host closes its end.
            let guestEnd = fds[1]
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let got = buffer.withUnsafeMutableBytes {
                        read(guestEnd, $0.baseAddress, $0.count)
                    }
                    if got < 0, errno == EINTR { continue }
                    if got <= 0 { break }
                }
                close(guestEnd)
            }
            return FileDescriptorConnection(adopting: fds[0])
        }
        let guest = ProtocolGuest(fd: fds[1], answersSteps: answersSteps, onPoweroff: onPoweroff)
        guests.withLock { $0.append(guest) }
        return FileDescriptorConnection(adopting: fds[0])
    }
}

private final class ProtocolDriver: VMDriver {
    let fake: ProtocolConnector
    var connector: any GuestConnector { fake }
    private let onStop: @Sendable (VMDriverStop) -> Void
    private let stops = Mutex(0)

    /// With `ignoresPoweroff` the guest takes `poweroff` and never powers off.
    init(
        ignoresPoweroff: Bool, answersSteps: Bool,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) {
        self.onStop = onStop
        fake = ProtocolConnector(
            answersSteps: answersSteps,
            onPoweroff: { if !ignoresPoweroff { onStop(.guestStopped) } })
    }

    var stopCalls: Int { stops.withLock { $0 } }

    /// The guest powers off by itself, as after a `poweroff` it took late.
    func guestStops() {
        onStop(.guestStopped)
    }

    /// The name of the first step the guest received.
    var firstStepName: String? {
        for message in fake.received {
            if case .provisionStep(let step) = message { return step.name }
        }
        return nil
    }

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
    private let ignoresPoweroff: Bool
    private let answersSteps: Bool

    init(ignoresPoweroff: Bool = false, answersSteps: Bool = true) {
        self.ignoresPoweroff = ignoresPoweroff
        self.answersSteps = answersSteps
    }

    /// The `poweroff` messages every guest received.
    var poweroffs: Int { all.flatMap(\.fake.received).filter { $0 == .poweroff }.count }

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
        let driver = ProtocolDriver(
            ignoresPoweroff: ignoresPoweroff, answersSteps: answersSteps, onStop: onStop)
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
        #expect(manifest.packages.installed.map(\.architecture) == ["arm64"])
        #expect(manifest.setuid.map(\.mode) == ["4755"], "the mode crossed the wire")
        let vms = try await h.database.read { db in try db.vms(in: .stopped) }
        #expect(vms.count == 1)
        #expect(vms.first?.kind == .build)
        #expect(vms.first?.buildId == built.buildId.rawValue)
        #expect(h.children(h.folder.vms).isEmpty, "the VM manager deleted the VM's folder")
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// Spec 8.4 step 8 and 8.8 step 10 on the build path: one `poweroff`, a grace of 10
    /// seconds, then the framework's `stop()`, and the build fails at step `poweroff` because
    /// the VM was forced. Before the fix the adapter sent its own `poweroff`, waited 10 seconds
    /// and then called the manager's `stop`, which sent a second one and waited 10 more.
    @Test func aGuestThatIgnoresPoweroffIsAskedOnceAndForcedAfterTheGrace() async throws {
        let h = try await BuildHarness()
        let factory = ProtocolDriverFactory(ignoresPoweroff: true)
        let clock = TestClock()
        let manager = VMManager(
            folder: h.folder, records: DatabaseVMRecords(database: h.database),
            driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 * gib), freeBytes: { 50 * gib }, clock: clock)
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: VMManagerBuildHost(manager: manager),
            freeBytes: h.free.function)
        let builder = GoldenImageBuilder(driver: driver, guest: h.guest)
        let request = h.request(image: try BuildHarness.image())
        let done = Mutex<GoldenBuildOutcome?>(nil)
        let build = Task {
            let outcome = try await builder.build(request)
            done.withLock { $0 = outcome }
        }

        let grace = VMManager.poweroffGrace
        #expect(
            await eventually {
                factory.poweroffs == 1 && clock.sleepers(atLeast: grace) == 1
            }, "the build reached poweroff and the grace began")
        clock.advance(by: grace - .seconds(1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(try #require(factory.all.first).stopCalls == 0, "no stop() inside the grace")
        clock.advance(by: .seconds(1))

        // A second poweroff with a second grace is the fault; let it run out so the test ends.
        var extraRounds = 0
        while done.withLock({ $0 }) == nil {
            if factory.poweroffs > 1 + extraRounds, clock.sleepers(atLeast: .seconds(1)) > 0 {
                extraRounds += 1
                clock.advance(by: grace)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await build.value
        #expect(extraRounds == 0, "the build waited for more than one grace")
        #expect(factory.poweroffs == 1, "poweroff is sent once")
        #expect(try #require(factory.all.first).stopCalls == 1, "stop() once, after the grace")

        guard case .built(let report)? = done.withLock({ $0 }) else {
            Issue.record("Expected a build report")
            await h.remove()
            return
        }
        #expect(report.outcome == .failed)
        #expect(report.failedStep == "poweroff")
        #expect(await manager.runningVMs.isEmpty)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// ADR 0007 and B16 on the build path: a dead network gateway stops the build VM through
    /// the VM manager with its fault, and the build's report, its row and its log say that the
    /// gateway stopped, at the step the build was on. Before, the reason was only "The build VM
    /// stopped before it answered."
    @Test func aDeadGatewayMidStepFailsTheBuildWithItsReasonAtThatStep() async throws {
        let h = try await BuildHarness()
        let factory = ProtocolDriverFactory(answersSteps: false)
        let manager = VMManager(
            folder: h.folder, records: DatabaseVMRecords(database: h.database),
            driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 * gib), freeBytes: { 50 * gib })
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: VMManagerBuildHost(manager: manager),
            freeBytes: h.free.function)
        let builder = GoldenImageBuilder(driver: driver, guest: h.guest)
        let request = h.request(image: try BuildHarness.image())
        let build = Task { try await builder.build(request) }

        #expect(await eventually { factory.all.first?.firstStepName != nil })
        let step = try #require(factory.all.first?.firstStepName)
        let vm = try #require(await manager.runningVMs.first)
        let fault = "network gateway stopped: av-netstack of \(vm.rawValue) ended (signal 9)."
        #expect(try await manager.stop(vm, fault: fault) == .forced)

        guard case .built(let report) = try await build.value else {
            Issue.record("Expected a build report")
            await h.remove()
            return
        }
        #expect(report.outcome == .failed)
        #expect(report.failedStep == step)
        #expect(report.message == fault, "\(report.message ?? "none")")
        let row = try #require(try await h.build(report.buildId))
        #expect(row.state == .failed)
        #expect(row.failedStep == step)
        let log = try h.logText(row.logBlob)
        #expect(log.contains("The build failed at step \"\(step)\": \(fault)"), "\(log)")
        #expect(log.contains("saw itself: The build VM stopped before it answered."))
        #expect(try await h.versions().isEmpty)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// Item 2 of the B16 follow-up: the gateway dies after `cleanImage`, while the VM manager
    /// waits out the grace of the build's `poweroff`, and the guest then powers off by itself.
    /// The build still fails and seals nothing, since aviaryd cannot know whether the guest
    /// still needed the network. Before, the build sealed.
    @Test func aDeadGatewayAfterCleanImageStillFailsTheBuild() async throws {
        let h = try await BuildHarness()
        let factory = ProtocolDriverFactory(ignoresPoweroff: true)
        let clock = TestClock()
        let manager = VMManager(
            folder: h.folder, records: DatabaseVMRecords(database: h.database),
            driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 * gib), freeBytes: { 50 * gib }, clock: clock)
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: VMManagerBuildHost(manager: manager),
            freeBytes: h.free.function)
        let builder = GoldenImageBuilder(driver: driver, guest: h.guest)
        let request = h.request(image: try BuildHarness.image())
        let build = Task { try await builder.build(request) }

        #expect(
            await eventually {
                factory.poweroffs == 1 && clock.sleepers(atLeast: VMManager.poweroffGrace) == 1
            }, "the build passed cleanImage and the grace of its poweroff began")
        let vm = try #require(await manager.runningVMs.first)
        let fault = "network gateway stopped: av-netstack of \(vm.rawValue) ended (exit status 1)."
        let faulted = Task { try await manager.stop(vm, fault: fault) }
        #expect(await eventually { await manager.fault(of: vm) != nil })
        try #require(factory.all.first).guestStops()

        #expect(try await faulted.value == .forced)
        guard case .built(let report) = try await build.value else {
            Issue.record("Expected a build report")
            await h.remove()
            return
        }
        #expect(report.outcome == .failed, "a gateway death before the VM stopped fails it")
        #expect(report.failedStep == "poweroff")
        #expect(report.message == fault, "\(report.message ?? "none")")
        #expect(report.image == nil)
        #expect(try #require(factory.all.first).stopCalls == 0, "the guest stopped by itself")
        #expect(try await h.versions().isEmpty, "nothing was sealed")
        #expect(h.children(h.folder.buildingImages).isEmpty)
        let log = try h.logText(try #require(try await h.build(report.buildId)).logBlob)
        #expect(log.contains("The build failed at step \"poweroff\": \(fault)"), "\(log)")
        await h.remove()
    }

    @Test func onlyACleanPowerOffCountsAsClean() {
        #expect(ManagedBuildVM.outcome(of: .poweredOff) == .clean)
        #expect(ManagedBuildVM.outcome(of: .forced) == .forced)
        #expect(ManagedBuildVM.outcome(of: .guestStopped) == .forced)
        #expect(ManagedBuildVM.outcome(of: .error("x")) == .forced)
    }
}
