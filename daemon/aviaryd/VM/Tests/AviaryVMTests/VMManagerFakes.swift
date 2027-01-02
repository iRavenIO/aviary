import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Darwin
import Foundation
import Synchronization
import Virtualization

@testable import AviaryVM

// Fakes for the VM manager tests: a driver with no VM, a guest over socket pairs, clocks that
// move only when the test says so, and a store that logs every write to the `vms` table.

// MARK: Clocks

/// A monotonic clock that moves only when the test says so.
final class ManualClock: TelemetryClock {
    private struct Sleeper {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .seconds(1_000)
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
    }

    private let state = Mutex(State())

    func now() -> Duration {
        state.withLock { $0.now }
    }

    /// True when someone sleeps until exactly `offset` from now. A longer sleep is somebody else's: a test that took it
    /// for its own would move the clock before the sleep it waits for has begun, and then hang.
    func hasSleeper(until offset: Duration) -> Bool {
        state.withLock { state in
            state.sleepers.values.contains { $0.deadline == state.now + offset }
        }
    }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = state.withLock { state -> Bool? in
                    if state.cancelled.contains(id) { return false }
                    if duration <= .zero { return true }
                    state.sleepers[id] = Sleeper(
                        deadline: state.now + duration, continuation: continuation)
                    return nil
                }
                switch outcome {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let now = state.now
            let ids = state.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// The wall clock of the `vms` rows.
final class WallClock: Sendable {
    private let value = Mutex<EpochMicroseconds>(1_800_000_000_000_000)

    var now: EpochMicroseconds { value.withLock { $0 } }

    func advance(byMicroseconds micros: EpochMicroseconds) {
        value.withLock { $0 += micros }
    }

    var function: @Sendable () -> EpochMicroseconds { { self.now } }
}

// MARK: Guest

/// What the fake guest does.
struct GuestBehaviour: Sendable {
    /// Sends `hello` when the host connects to the control port.
    var sayHello = true
    /// Powers the VM off when it gets `poweroff`.
    var obeyPoweroff = true
    /// The first control connection ends inside a frame after the hello, as when the guest
    /// agent is killed while it writes (`GuestChannelNotice.streamCutShort`).
    var cutFirstControlShort = false
}

/// The guest end of one control connection: sends `hello` and reads the host's messages.
final class FakeGuestControl: Sendable {
    private let fd: Int32
    private let received = Mutex<[HostControlMessage]>([])
    private let closed = Mutex(false)

    init(
        fd: Int32, behaviour: GuestBehaviour, cutShort: Bool = false,
        onPoweroff: @escaping @Sendable () -> Void
    ) {
        self.fd = fd
        if behaviour.sayHello {
            let hello = GuestControlMessage.hello(
                GuestHello(
                    protocolNumber: GuestProtocol.current, guestVersion: "0.1.0-test",
                    os: "Ubuntu 24.04 LTS", bootTime: 1, imageId: ""))
            if let bytes = try? hello.frame().encoded() {
                _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            }
        }
        if cutShort {
            // A frame header that promises 10 bytes, then one byte, then the end.
            let part: [UInt8] = [0, 0, 0, 10, MessageFrameType.json, 0x7B]
            _ = part.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            shutdown(fd, SHUT_RDWR)
        }
        let obey = behaviour.obeyPoweroff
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
                    if message == .poweroff, obey { onPoweroff() }
                }
            }
            closeOnce()
        }
    }

    var messages: [HostControlMessage] { received.withLock { $0 } }

    func closeOnce() {
        let first = closed.withLock { (done: inout Bool) -> Bool in
            defer { done = true }
            return !done
        }
        // Shut down first: a close alone does not wake the guest's blocked read.
        if first {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }
}

/// Connects the host to the fake guest: the control port over a stream socket pair; the
/// events port is never listened on in these tests.
final class FakeConnector: GuestConnector {
    private let behaviour: GuestBehaviour
    private let onPoweroff: @Sendable () -> Void
    private let guests = Mutex<[FakeGuestControl]>([])

    init(behaviour: GuestBehaviour, onPoweroff: @escaping @Sendable () -> Void) {
        self.behaviour = behaviour
        self.onPoweroff = onPoweroff
    }

    var controlGuests: [FakeGuestControl] { guests.withLock { $0 } }

    var received: [HostControlMessage] { controlGuests.flatMap(\.messages) }

    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        guard port == .control else {
            throw AviaryError(.invalidState, message: "The fake guest does not listen there.")
        }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        let guest = guests.withLock { guests -> FakeGuestControl in
            let guest = FakeGuestControl(
                fd: fds[1], behaviour: behaviour,
                cutShort: behaviour.cutFirstControlShort && guests.isEmpty,
                onPoweroff: onPoweroff)
            guests.append(guest)
            return guest
        }
        _ = guest
        return FileDescriptorConnection(adopting: fds[0])
    }

    func closeAll() {
        for guest in controlGuests { guest.closeOnce() }
    }
}

// MARK: Driver

/// A driver with no VM behind it.
final class FakeVMDriver: VMDriver {
    private struct State {
        var startCalls = 0
        var stopCalls = 0
        var pauseCalls = 0
        var resumeCalls = 0
    }

    let role: LinuxVMRole
    let hasSeed: Bool
    let fileSystemDevices: Int
    let consoleWriter: FileHandle?
    let networkFD: Int32
    let fake: FakeConnector
    var connector: any GuestConnector { fake }
    private let failStart: Bool
    private let onStop: @Sendable (VMDriverStop) -> Void
    private let state = Mutex(State())

    init(
        configuration: LinuxVMConfiguration, behaviour: GuestBehaviour, failStart: Bool,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) {
        let config = configuration.configuration
        role = configuration.expectation.role
        hasSeed = config.storageDevices.count > 1
        fileSystemDevices = config.directorySharingDevices.count
        consoleWriter =
            (config.serialPorts.first?.attachment as? VZFileHandleSerialPortAttachment)?
            .fileHandleForWriting
        networkFD =
            (config.networkDevices.first?.attachment as? VZFileHandleNetworkDeviceAttachment)?
            .fileHandle.fileDescriptor ?? -1
        self.failStart = failStart
        self.onStop = onStop
        fake = FakeConnector(behaviour: behaviour, onPoweroff: { onStop(.guestStopped) })
    }

    var startCalls: Int { state.withLock { $0.startCalls } }
    var stopCalls: Int { state.withLock { $0.stopCalls } }
    var pauseCalls: Int { state.withLock { $0.pauseCalls } }
    var resumeCalls: Int { state.withLock { $0.resumeCalls } }

    func start() async throws(AviaryError) {
        state.withLock { $0.startCalls += 1 }
        if failStart { throw AviaryError(.internal, message: "The fake VM did not start.") }
    }

    func stop() async throws(AviaryError) {
        state.withLock { $0.stopCalls += 1 }
        onStop(.forced)
    }

    func pause() async throws(AviaryError) {
        state.withLock { $0.pauseCalls += 1 }
    }

    func resume() async throws(AviaryError) {
        state.withLock { $0.resumeCalls += 1 }
    }

    /// The guest powers off without being asked.
    func guestStops() {
        onStop(.guestStopped)
    }

    func writeConsole(_ text: String) throws {
        try consoleWriter?.write(contentsOf: Data(text.utf8))
    }
}

final class FakeDriverFactory: VMDriverFactory {
    private struct State {
        var drivers: [FakeVMDriver] = []
        var behaviour = GuestBehaviour()
        var failStart = false
    }

    private let state = Mutex(State())

    var drivers: [FakeVMDriver] { state.withLock { $0.drivers } }

    func set(behaviour: GuestBehaviour) { state.withLock { $0.behaviour = behaviour } }
    func set(failStart: Bool) { state.withLock { $0.failStart = failStart } }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        let (behaviour, failStart) = state.withLock { ($0.behaviour, $0.failStart) }
        let driver = FakeVMDriver(
            configuration: configuration, behaviour: behaviour, failStart: failStart,
            onStop: onStop)
        state.withLock { $0.drivers.append(driver) }
        return driver
    }

    func closeAll() {
        for driver in drivers { driver.fake.closeAll() }
    }
}

// MARK: Records and events

/// One write to the `vms` table.
struct RecordWrite: Sendable, Equatable {
    var id: VMID
    var state: VMState
}

/// The database store, with a log of every write.
final class LoggingRecords: VMRecordStore {
    private let inner: DatabaseVMRecords
    private let log = Mutex<[RecordWrite]>([])

    init(database: AviaryDatabase) {
        inner = DatabaseVMRecords(database: database)
    }

    /// Runs the test marks as keeping their disk; the others are read from the database.
    let keptRuns = Mutex<Set<RunID>>([])

    func vm(id: VMID) async throws(AviaryError) -> VM? {
        try await inner.vm(id: id)
    }

    func runKeepsDisk(_ run: RunID) async throws(AviaryError) -> Bool {
        if keptRuns.withLock({ $0.contains(run) }) { return true }
        return try await inner.runKeepsDisk(run)
    }

    var writes: [RecordWrite] { log.withLock { $0 } }

    func states(of id: VMID) -> [VMState] {
        writes.filter { $0.id == id }.map(\.state)
    }

    func insertVM(_ make: @escaping @Sendable (VMID) -> VM) async throws(AviaryError) -> VM {
        let vm = try await inner.insertVM(make)
        log.withLock { $0.append(RecordWrite(id: vm.id, state: vm.state)) }
        return vm
    }

    func updateVM(
        id: VMID, state: VMState, startedAt: EpochMicroseconds?, stoppedAt: EpochMicroseconds?,
        deleteAfter: EpochMicroseconds?
    ) async throws(AviaryError) {
        try await inner.updateVM(
            id: id, state: state, startedAt: startedAt, stoppedAt: stoppedAt,
            deleteAfter: deleteAfter)
        log.withLock { $0.append(RecordWrite(id: id, state: state)) }
    }

    func vmsLeftRunning() async throws(AviaryError) -> [VM] {
        try await inner.vmsLeftRunning()
    }

    func vmsDue(forDeletionAt time: EpochMicroseconds) async throws(AviaryError) -> [VM] {
        try await inner.vmsDue(forDeletionAt: time)
    }
}

final class EventLog: Sendable {
    private let log = Mutex<[VMManagerEvent]>([])

    var events: [VMManagerEvent] { log.withLock { $0 } }

    var handler: @Sendable (VMManagerEvent) -> Void {
        { event in self.log.withLock { $0.append(event) } }
    }

    func stopReason(_ id: VMID) -> VMStopReason? {
        for event in events {
            if case .stopped(let vm, let reason) = event, vm == id { return reason }
        }
        return nil
    }
}

final class FreeSpaceValue: Sendable {
    private let value: Mutex<UInt64>

    init(_ bytes: UInt64) {
        value = Mutex(bytes)
    }

    func set(_ bytes: UInt64) { value.withLock { $0 = bytes } }

    var function: @Sendable () throws(AviaryError) -> UInt64 {
        { () throws(AviaryError) -> UInt64 in self.value.withLock { $0 } }
    }
}

/// Polls `condition` until it holds or `timeout` seconds pass.
func eventually(
    timeout: Double = 60, _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}
