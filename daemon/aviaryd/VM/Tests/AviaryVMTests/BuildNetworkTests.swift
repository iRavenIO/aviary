import AviaryGateway
import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryVM

// The build network of task 27 in a Debug build: av-netstack for build and run VMs, and the gateway crash of ADR 0007 when the helper dies. The helper here is /bin/sleep or
// /bin/sh, never a real netstack, and no VM boots.

/// Collects the messages of the attacher and the network.
private final class Messages: Sendable {
    private let lines = Mutex<[String]>([])
    private let losses = Mutex<[(VMID, String)]>([])

    var all: [String] { lines.withLock { $0 } }
    var lost: [(VMID, String)] { losses.withLock { $0 } }

    func add(_ line: String) { lines.withLock { $0.append(line) } }
    func lose(_ vm: VMID, _ message: String) { losses.withLock { $0.append((vm, message)) } }
}

private let sleepFor30: @Sendable (String) -> [String] = { _ in ["30"] }

private func attacher(
    _ messages: Messages, executable: String = "/bin/sleep",
    arguments: @escaping @Sendable (String) -> [String] = sleepFor30
) -> NetstackAttacher {
    NetstackAttacher(
        executable: URL(fileURLWithPath: executable), arguments: arguments,
        log: { messages.add($0) }, onGatewayStopped: { messages.lose($0, $1) })
}

private let vmID = VMID(rawValue: "vm-027")
private let mac = "02:00:00:aa:bb:01"

/// True once a send on `fd` fails for a reason other than a full buffer: the peer is gone.
private func linkIsCut(_ fd: Int32) async -> Bool {
    var byte: UInt8 = 1
    for _ in 0..<100 {
        if send(fd, &byte, 1, MSG_DONTWAIT) == -1, errno != EAGAIN, errno != ENOBUFS {
            return true
        }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return false
}

/// The pid of the helper the attacher started, from its start line.
private func helperPID(_ messages: Messages) -> pid_t? {
    for line in messages.all where line.contains("started as process ") {
        let digits = line.split(separator: " ").last?.trimmingCharacters(in: .punctuationCharacters)
        return digits.flatMap { pid_t($0) }
    }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct NetstackAttacherTests {
    @Test func theDefaultArgumentsGiveTheSocketAndTheMAC() {
        #expect(NetstackAttacher.defaultArguments(mac) == ["--fd", "3", "--mac", mac])
    }

    @Test func aBuildVMGetsAHelperAndTheParentDropsItsCopy() async throws {
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let attachment = try await attacher(messages).attach(
            pair, vm: vmID, role: .goldenBuild, macAddress: mac)
        #expect(attachment is NetstackAttachment)
        #expect(pair.hostEnd == -1, "B16: the parent closed its copy of the helper's end")
        #expect(helperPID(messages) != nil)
        await attachment.detach()
        #expect(await linkIsCut(pair.vmEnd), "the helper held the only other end")
        #expect(messages.lost.isEmpty, "a stop asked for is no gateway crash")
        pair.closeVMEnd()
    }

    @Test func theHelperGetsTheSocketAtDescriptorThree() async throws {
        let messages = Messages()
        let pair = try NetworkSocketPair()
        // The shell ends at once unless descriptor 3 is a socket, which the start check sees.
        let checked = attacher(
            messages, executable: "/bin/sh",
            arguments: { _ in ["-c", "test -S /dev/fd/3 || exit 7; exec /bin/sleep 30"] })
        let attachment = try await checked.attach(
            pair, vm: vmID, role: .baseBuild, macAddress: mac)
        await attachment.detach()
        pair.closeVMEnd()

        let other = try NetworkSocketPair()
        let wrong = attacher(
            messages, executable: "/bin/sh",
            arguments: { _ in ["-c", "test -S /dev/fd/4 || exit 7; exec /bin/sleep 30"] })
        await #expect(throws: AviaryError.self) {
            _ = try await wrong.attach(other, vm: vmID, role: .baseBuild, macAddress: mac)
        }
    }

    @Test func aRunVMGetsTheNetstackInADebugBuild() async throws {
        // R6: in a Debug build a run VM attaches to av-netstack like a build VM. In a Release
        // build BuildNetwork gives the drain (the Release scan is tests/security/release-network.sh).
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let attachment = try await attacher(messages).attach(
            pair, vm: vmID, role: .run, macAddress: mac)
        #expect(!(attachment is NetworkDrain), "R6: a Debug run VM has the netstack")
        #expect(helperPID(messages) != nil, "a helper was started")
        await attachment.detach()
        pair.closeVMEnd()
    }

    @Test func aKilledHelperIsAGatewayCrash() async throws {
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let attachment = try await attacher(messages).attach(
            pair, vm: vmID, role: .goldenBuild, macAddress: mac)
        let pid = try #require(helperPID(messages))
        #expect(kill(pid, SIGKILL) == 0)

        #expect(await eventually(timeout: 2) { !messages.lost.isEmpty })
        let lost = messages.lost
        #expect(lost.count == 1)
        #expect(lost.first?.0 == vmID)
        let message = lost.first?.1 ?? ""
        #expect(message.hasPrefix("network gateway stopped"), "ADR 0007's reason: \(message)")
        #expect(message.contains("signal 9"))
        #expect(message.contains(vmID.rawValue))
        #expect(await linkIsCut(pair.vmEnd), "the guest loses its link with the helper")

        await attachment.detach()
        #expect(messages.lost.count == 1, "the crash is reported once")
        pair.closeVMEnd()
    }

    @Test func aHelperThatEndsAtOnceFailsTheStart() async throws {
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let failing = attacher(messages, executable: "/usr/bin/false", arguments: { _ in [] })
        do {
            _ = try await failing.attach(pair, vm: vmID, role: .goldenBuild, macAddress: mac)
            Issue.record("the start of a helper that ended at once succeeded")
        } catch {
            #expect(error.message.contains("ended at once"))
            #expect(error.message.contains("exit status 1"))
        }
        #expect(messages.lost.isEmpty, "a helper that never ran is no gateway crash")
        pair.closeVMEnd()
    }

    @Test func aMissingHelperFailsTheStart() async throws {
        let messages = Messages()
        let pair = try NetworkSocketPair()
        let missing = attacher(messages, executable: "/nonexistent/av-netstack")
        do {
            _ = try await missing.attach(pair, vm: vmID, role: .goldenBuild, macAddress: mac)
            Issue.record("the start without a helper succeeded")
        } catch {
            #expect(error.code == .notFound)
            #expect(error.message.contains("/nonexistent/av-netstack"))
        }
        #expect(pair.hostEnd >= 0, "the caller still owns the host end")
        pair.closeHostEnd()
        pair.closeVMEnd()
    }
}

/// A VM manager over a temporary data folder and the fake driver, with the build network.
private final class NetworkHarness: Sendable {
    let home: URL
    let folder: DataFolder
    let database: AviaryDatabase
    let records: LoggingRecords
    let factory = FakeDriverFactory()
    let network: BuildNetwork
    let manager: VMManager
    let sourceDisk: URL
    let messages = Messages()
    let events = EventLog()

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-buildnetwork-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        records = LoggingRecords(database: database)
        let imageFolder = folder.projectImages.appendingPathComponent("img_test", isDirectory: true)
        try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        sourceDisk = imageFolder.appendingPathComponent("disk.raw")
        try Data(repeating: 0xA5, count: 64 * 1024).write(to: sourceDisk)
        let messages = self.messages
        network = BuildNetwork(
            netstack: URL(fileURLWithPath: "/bin/sleep"), log: { messages.add($0) },
            report: { messages.add("report: \($0)") }, netstackArguments: sleepFor30)
        manager = VMManager(
            folder: folder, records: records, driverFactory: factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: MemoryBudget(totalBytes: 64 << 30), network: network.attacher,
            freeBytes: { 50 << 30 }, events: events.handler)
        network.stopsVMs(of: manager)
    }

    func request(role: LinuxVMRole) -> VMStartRequest {
        VMStartRequest(
            role: role, imageId: .golden(ImageID(generator: ULIDGenerator())),
            sourceDisk: sourceDisk,
            buildId: role.isBuild ? BuildID(generator: ULIDGenerator()) : nil, cpuCount: 2,
            memorySize: 2 << 30)
    }

    func remove() async {
        factory.closeAll()
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BuildNetworkTests {
    @Test func aDebugBuildGivesBuildVMsTheNetstack() {
        #expect(BuildNetwork.startsNetstack)
        let network = BuildNetwork(netstack: URL(fileURLWithPath: "/bin/sleep"))
        #expect(network.attacher is NetstackAttacher)
    }

    @Test func aDeadNetstackStopsItsBuildVM() async throws {
        let h = try NetworkHarness()
        let vm = try await h.manager.start(h.request(role: .goldenBuild))
        #expect(await eventually { h.records.states(of: vm.id).contains(.running) })
        let pid = try #require(helperPID(h.messages))
        #expect(kill(pid, SIGKILL) == 0)

        #expect(
            await eventually { h.records.states(of: vm.id).last == .stopped },
            "the gateway crash stops the VM (ADR 0007)")
        #expect(await h.manager.runningVMs.isEmpty)
        let reports = h.messages.all.filter { $0.hasPrefix("report: ") }
        #expect(reports.count == 1)
        #expect(reports.first?.contains("network gateway stopped") == true)
        #expect(
            await eventually { h.factory.drivers.first?.fake.received == [.poweroff] },
            "it ends as a Stop does")
        // The fake guest powers off at once, yet the stop is forced, never clean, and carries
        // the reason for the build (ADR 0007: the person sees "network gateway stopped").
        #expect(h.events.stopReason(vm.id) == .forced)
        #expect(vm.fault?.hasPrefix("network gateway stopped") == true, "\(vm.fault ?? "none")")
        #expect(vm.fault?.contains("signal 9") == true)
        await h.remove()
    }

    @Test func aBuildVMThatStopsStopsItsNetstackWithoutACrash() async throws {
        let h = try NetworkHarness()
        let vm = try await h.manager.start(h.request(role: .goldenBuild))
        let pid = try #require(helperPID(h.messages))
        try await h.manager.stop(vm.id)
        #expect(kill(pid, 0) == -1, "the helper is gone after the VM stopped")
        #expect(h.messages.all.allSatisfy { !$0.hasPrefix("report: ") })
        await h.remove()
    }

    @Test func aRunVMStartsANetstackAndStopsItWithTheVM() async throws {
        // R6: in a Debug build a run VM has the netstack like a build VM.
        let h = try NetworkHarness()
        let vm = try await h.manager.start(h.request(role: .run))
        let pid = try #require(helperPID(h.messages))
        try await h.manager.stop(vm.id)
        #expect(kill(pid, 0) == -1, "the helper is gone after the VM stopped")
        await h.remove()
    }
}
