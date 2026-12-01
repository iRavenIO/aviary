import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Darwin
import Dispatch
import Foundation
import GRDB
import Synchronization
import Virtualization

// The VM manager of spec 8.8 (steps 2, 3, 6, 7 and 10), 8.11 and 13.9 to 13.12, for run and
// build VMs alike.
//
// Nothing here assumes a coding agent in a terminal (handover section 7): a VM is a disk, a
// console, a network device and the guest channels. What runs inside is the caller's business.
//
// No timeout here ends a VM on its own (amendment B18, plan ruling Q9). The guest channels
// report "no response from the VM" and the VM keeps running. Only `stop(_:)`, which the person
// or a build's step timeout asks for, ends a VM, and only its 10 second grace after the
// `poweroff` message (spec 8.8 step 10) leads to the framework's stop().
//
// Saved machine state is never used (spec 8.7): every VM boots from a fresh clone.

// MARK: Requests and results

/// The workspace share of a run VM (M2 plan task 6). The manager calls `verify()` just before it
/// builds the configuration, so the check and the share are not far apart in time (A8).
///
/// The shared folder is never the verified root. It is always `vms/<vm-id>/share/` of the data
/// folder, which the manager makes; the run coordinator puts the workspace into it later. The
/// verified root is only checked here. The real type (`ShareRoot`, tasks 3 and 9) adopts this.
public protocol VerifiedShareFolder: Sendable {
    /// Throws when the identity of the verified root no longer holds. The start is then refused
    /// and nothing is shared.
    func verify() throws(AviaryError)
}

/// What to start.
public struct VMStartRequest: Sendable {
    /// Run, Golden Image build or base image build (task 6).
    public var role: LinuxVMRole
    /// The image version the VM boots from, or for a build VM the image it clones.
    public var imageId: AnyImageID
    /// The sealed RAW disk to clone (spec 8.8 step 3, 8.4 step 3).
    public var sourceDisk: URL
    /// The build a build VM belongs to. Required for build VMs, nil for runs.
    public var buildId: BuildID?
    /// Grow the clone to this many bytes (spec 8.4 step 3: `image.disk`). Nil keeps its size.
    public var diskSize: UInt64?
    /// The cloud-init seed. Base builds only (B13).
    public var seedDisk: URL?
    /// `image.rosetta` of the image (task 6 decides who gets the share).
    public var rosetta: Bool
    /// From the effective `run.vm` values, or Small for builds (B7).
    public var cpuCount: Int
    /// Bytes. From the effective `run.vm` values, or Small for builds (B7).
    public var memorySize: UInt64
    /// `advanced.keepVM` (spec 5.16): keep the VM's folder 24 hours after it stops.
    public var keepVM: Bool
    /// The run the VM serves, for the `vms` row.
    public var runId: RunID?
    /// The resource profile for the `vms` row (spec 13.10).
    public var profile: RecordJSON?
    /// A run VM with the workspace share: the manager verifies it, makes `vms/<vm-id>/share/`
    /// and shares that folder, read-write, with tag `share`. Refused for a build VM (MC-2).
    public var share: (any VerifiedShareFolder)?

    public init(
        role: LinuxVMRole,
        imageId: AnyImageID,
        sourceDisk: URL,
        buildId: BuildID? = nil,
        diskSize: UInt64? = nil,
        seedDisk: URL? = nil,
        rosetta: Bool = false,
        cpuCount: Int,
        memorySize: UInt64,
        keepVM: Bool = false,
        runId: RunID? = nil,
        profile: RecordJSON? = nil,
        share: (any VerifiedShareFolder)? = nil
    ) {
        self.role = role
        self.imageId = imageId
        self.sourceDisk = sourceDisk
        self.buildId = buildId
        self.diskSize = diskSize
        self.seedDisk = seedDisk
        self.rosetta = rosetta
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.keepVM = keepVM
        self.runId = runId
        self.profile = profile
        self.share = share
    }
}

/// One console line of a VM, with the host's time when its end arrived.
public struct ConsoleLine: Sendable, Equatable, Hashable {
    public var time: EpochMicroseconds
    /// The line without its line break, decoded as UTF-8 with replacement characters.
    public var text: String
    /// True when the line was longer than `VMManager.maxConsoleLineBytes` and was cut there;
    /// the rest follows as the next line.
    public var truncated: Bool

    public init(time: EpochMicroseconds, text: String, truncated: Bool = false) {
        self.time = time
        self.text = text
        self.truncated = truncated
    }

    /// The line as `console.log` holds it: an RFC 3339 UTC time with microseconds, a space, the
    /// text.
    public var logText: String { "\(Self.timestamp(time)) \(text)\n" }

    /// RFC 3339 in UTC with six decimals, for example `2026-11-20T09:30:00.000001Z`.
    public static func timestamp(_ time: EpochMicroseconds) -> String {
        var seconds = time_t(time.quotientAndRemainder(dividingBy: 1_000_000).quotient)
        var micros = time.quotientAndRemainder(dividingBy: 1_000_000).remainder
        if micros < 0 {
            seconds -= 1
            micros += 1_000_000
        }
        var parts = tm()
        gmtime_r(&seconds, &parts)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ", Int(parts.tm_year) + 1900,
            Int(parts.tm_mon) + 1, Int(parts.tm_mday), Int(parts.tm_hour), Int(parts.tm_min),
            Int(parts.tm_sec), Int(micros))
    }
}

/// Where one VM's output goes besides its files.
public struct VMSinks: Sendable {
    /// Every console line, in order. For the build log or the guest log.
    public var console: @Sendable (ConsoleLine) -> Void
    /// The guest channels' handlers: step output, records, the gap hook.
    public var guest: GuestChannelHandlers

    public init(
        console: @escaping @Sendable (ConsoleLine) -> Void = { _ in },
        guest: GuestChannelHandlers = GuestChannelHandlers()
    ) {
        self.console = console
        self.guest = guest
    }
}

/// A VM that started.
public struct StartedVM: Sendable {
    public let id: VMID
    public let role: LinuxVMRole
    /// `vms/<vm-id>/`: the EFI variable store, `console.log` and, for a run VM, the disk.
    public let folder: URL
    /// The VM's disk: `vms/<vm-id>/disk.raw`, or for a build VM
    /// `images/.building/<build-id>/disk.raw` (spec 8.4 step 3).
    public let disk: URL
    public let consoleLog: URL
    /// The guest channels (task 13). The VM manager closes them when the VM stops.
    public let channels: GuestChannels
    /// The new generic machine identifier (spec 8.8 step 3).
    public let machineIdentifier: Data
    public let macAddress: String
    /// `vms/<vm-id>/share/`, the folder behind the `share` device, when the request had a share.
    /// It is inside `folder`, so it goes with it.
    public let shareFolder: URL?
    /// The B14 disk modes and the balloon, as written at the top of the console log.
    public let configurationSummary: String
    let faultNote: VMFaultNote

    /// Why something outside the guest stopped the VM, when `VMManager.stop(_:fault:)` asked
    /// for the stop before the VM had stopped. Nil otherwise. It stays readable after the VM is
    /// gone, so the VM's owner can say why it failed (ADR 0007: "network gateway stopped").
    public var fault: String? { faultNote.message }
}

/// The fault of one VM, shared by the manager's entry and the `StartedVM` it returned. Set once.
final class VMFaultNote: Sendable {
    private let value = Mutex<String?>(nil)

    var message: String? { value.withLock { $0 } }

    /// Keeps the first message. Returns true when this call set it.
    @discardableResult
    func set(_ message: String) -> Bool {
        value.withLock { value in
            guard value == nil else { return false }
            value = message
            return true
        }
    }
}

/// Why a VM stopped.
public enum VMStopReason: Sendable, Equatable, Hashable {
    /// The guest powered off after the `poweroff` message, within the grace.
    case poweredOff
    /// The guest did not power off in time, or could not be asked, so the framework's `stop()`
    /// ended it.
    case forced
    /// The guest stopped by itself, without being asked.
    case guestStopped
    /// The framework stopped the VM because of an error.
    case error(String)
}

/// What the VM manager tells its owner. Called on the manager's actor; return quickly.
public enum VMManagerEvent: Sendable, Equatable {
    /// A request waits for memory (spec 8.8 step 2: the run is Queued with this reason).
    case waitingForMemory(requested: UInt64, available: UInt64)
    /// A state written to the `vms` table.
    case state(VMID, VMState)
    /// A record of the VM's guest channels.
    case guest(VMID, GuestChannelRecord)
    /// The VM was paused because the disk is nearly full, with the message of ADR 0007.
    case paused(VMID, String)
    case resumed(VMID)
    /// The VM stopped, and why.
    case stopped(VMID, VMStopReason)
    /// Something in a VM's cleanup failed. The message says what is left.
    case cleanupFailed(VMID, String)
}

// MARK: Records

/// The `vms` table, as the VM manager uses it (spec 13.10).
public protocol VMRecordStore: Sendable {
    /// Allocates the next VM id and inserts the row `make` builds for it, in one transaction.
    func insertVM(_ make: @escaping @Sendable (VMID) -> VM) async throws(AviaryError) -> VM
    /// Writes a state and the times that go with it. A nil time leaves the stored one.
    func updateVM(
        id: VMID, state: VMState, startedAt: EpochMicroseconds?, stoppedAt: EpochMicroseconds?,
        deleteAfter: EpochMicroseconds?
    ) async throws(AviaryError)
    /// Every VM not marked stopped.
    func vmsLeftRunning() async throws(AviaryError) -> [VM]
    /// Stopped VMs whose `deleteAfter` has passed.
    func vmsDue(forDeletionAt time: EpochMicroseconds) async throws(AviaryError) -> [VM]
}

/// The real store: the Aviary database (task 4).
public struct DatabaseVMRecords: VMRecordStore {
    private let database: AviaryDatabase

    public init(database: AviaryDatabase) {
        self.database = database
    }

    public func insertVM(_ make: @escaping @Sendable (VMID) -> VM) async throws(AviaryError) -> VM {
        try await Self.mapped("add the VM") {
            try await database.write { db in
                let vm = make(try db.allocateVMID())
                try vm.insert(db)
                return vm
            }
        }
    }

    public func updateVM(
        id: VMID, state: VMState, startedAt: EpochMicroseconds?, stoppedAt: EpochMicroseconds?,
        deleteAfter: EpochMicroseconds?
    ) async throws(AviaryError) {
        try await Self.mapped("record the state of \(id.rawValue)") {
            try await database.write { db in
                try db.updateVM(
                    id: id, state: state, startedAt: startedAt, stoppedAt: stoppedAt,
                    deleteAfter: deleteAfter)
            }
        }
    }

    public func vmsLeftRunning() async throws(AviaryError) -> [VM] {
        try await Self.mapped("read the VMs") {
            try await database.read { db in try db.vmsLeftRunning() }
        }
    }

    public func vmsDue(forDeletionAt time: EpochMicroseconds) async throws(AviaryError) -> [VM] {
        try await Self.mapped("read the VMs") {
            try await database.read { db in try db.vmsDue(forDeletionAt: time) }
        }
    }

    private static func mapped<T: Sendable>(
        _ action: String, _ body: () async throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await body()
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "Aviary could not \(action): \(error)")
        }
    }
}

// MARK: Network

/// What sits at the host end of a VM's network socket pair (MC-5).
public protocol VMNetworkAttacher: Sendable {
    /// Takes the host end of `pair` before the VM starts. An attacher that hands the end to a
    /// helper calls `pair.closeHostEnd()` once the helper runs (amendment B16).
    func attach(
        _ pair: NetworkSocketPair, vm: VMID, role: LinuxVMRole, macAddress: String
    ) async throws(AviaryError) -> any VMNetworkAttachment
}

/// A network attachment of one VM, ended after the VM stops.
public protocol VMNetworkAttachment: Sendable {
    func detach() async
}

/// Plan ruling R7: `aviaryd` holds the host end and reads and drops every frame, so the VM has
/// a network device and no network. M1 uses it for every VM; task 27 brings `av-netstack` for
/// build VMs as another attacher.
public struct DrainingNetworkAttacher: VMNetworkAttacher {
    public init() {}

    public func attach(
        _ pair: NetworkSocketPair, vm: VMID, role: LinuxVMRole, macAddress: String
    ) async throws(AviaryError) -> any VMNetworkAttachment {
        try NetworkDrain(pair: pair)
    }
}

/// Reads and drops the datagrams that reach the host end of a socket pair.
final class NetworkDrain: VMNetworkAttachment, @unchecked Sendable {
    // @unchecked: `source` is set once in `init` and then used only on `queue`; the count is
    // guarded by a mutex.
    private let queue = DispatchQueue(label: "aviary.vm.network-drain")
    private var source: DispatchSourceRead?
    private let count = Mutex(0)

    init(pair: NetworkSocketPair) throws(AviaryError) {
        let fd = pair.hostEnd
        let flags = fcntl(fd, F_GETFL)
        guard fd >= 0, flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw AviaryError(
                .internal, message: "Aviary could not prepare the VM's network socket pair.")
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let got = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                if got > 0 {
                    self?.count.withLock { $0 += 1 }
                    continue
                }
                if got < 0, errno == EINTR { continue }
                // Nothing left for now, or an empty datagram. The source fires again when more
                // arrives. The VM end is closed only after the drain stops, so no end of file
                // makes the source fire for ever.
                return
            }
        }
        // The descriptor is closed only after the source has stopped watching it.
        source.setCancelHandler { pair.closeHostEnd() }
        self.source = source
        source.resume()
    }

    /// The datagrams dropped so far.
    var drainedCount: Int { count.withLock { $0 } }

    func detach() async {
        queue.sync { source?.cancel() }
    }
}

// MARK: Console

/// Reads a VM's console (spec 8.2 console row) into `console.log`, with timestamps, and into
/// a sink.
///
/// The console pipe's read end is non-blocking and read on the capture's own queue, so a guest
/// that writes a lot never blocks a Swift concurrency thread. Spec is silent on a line limit;
/// a line longer than `VMManager.maxConsoleLineBytes` is cut there, so a guest cannot make
/// `aviaryd` hold an unbounded line (amendment A2: the daemon reads VM output).
final class ConsoleCapture: @unchecked Sendable {
    // @unchecked: every field but `writeHandle` is used only on `queue`.
    let writeHandle: FileHandle
    private let writeFD: Int32
    private let readFD: Int32
    private let logFD: Int32
    private let queue = DispatchQueue(label: "aviary.vm.console")
    private let sink: @Sendable (ConsoleLine) -> Void
    private let now: @Sendable () -> EpochMicroseconds
    private var source: DispatchSourceRead?
    private var pending: [UInt8] = []
    private var finished = false

    init(
        logFile: URL, sink: @escaping @Sendable (ConsoleLine) -> Void,
        now: @escaping @Sendable () -> EpochMicroseconds
    ) throws(AviaryError) {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw Self.failure("open the console pipe") }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let flags = fcntl(fds[0], F_GETFL)
        let log = open(
            logFile.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard flags >= 0, fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) == 0, log >= 0 else {
            let error = Self.failure("open \(logFile.lastPathComponent)")
            close(fds[0])
            close(fds[1])
            if log >= 0 { close(log) }
            throw error
        }
        readFD = fds[0]
        writeFD = fds[1]
        logFD = log
        writeHandle = FileHandle(fileDescriptor: fds[1], closeOnDealloc: false)
        self.sink = sink
        self.now = now
        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { [readFD] in close(readFD) }
        self.source = source
        source.resume()
    }

    /// Writes one line of the host's own, such as the configuration summary.
    func note(_ text: String) {
        queue.sync { emit(ConsoleLine(time: now(), text: text)) }
    }

    /// Writes one line of the host's own to `console.log` only, not to the sink. For what the
    /// sink's owner records in its own words, such as the notices of the guest channels, which
    /// a build driver writes to its build log. Does nothing after `finish()`.
    func logOnly(_ text: String) {
        queue.sync {
            guard !finished else { return }
            emit(ConsoleLine(time: now(), text: text), toSink: false)
        }
    }

    /// Ends the capture after the VM has stopped: closes the VM's end, reads what is left,
    /// writes a last partial line and closes the log. Safe to call more than once.
    func finish() {
        queue.sync {
            guard !finished else { return }
            finished = true
            close(writeFD)
            drain()
            if !pending.isEmpty { emitPending(truncated: false) }
            source?.cancel()
            source = nil
            close(logFD)
        }
    }

    /// Runs on `queue` only.
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let got = buffer.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
            if got > 0 {
                take(buffer[0..<got])
                continue
            }
            if got < 0, errno == EINTR { continue }
            if got == 0 { source?.cancel() }
            return
        }
    }

    private func take(_ bytes: ArraySlice<UInt8>) {
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                emitPending(truncated: false)
                continue
            }
            pending.append(byte)
            if pending.count >= VMManager.maxConsoleLineBytes { emitPending(truncated: true) }
        }
    }

    private func emitPending(truncated: Bool) {
        if !truncated, pending.last == UInt8(ascii: "\r") { pending.removeLast() }
        let text = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: true)
        emit(ConsoleLine(time: now(), text: text, truncated: truncated))
    }

    private func emit(_ line: ConsoleLine, toSink: Bool = true) {
        let bytes = Array(line.logText.utf8)
        var offset = 0
        while offset < bytes.count {
            let wrote = bytes.withUnsafeBytes {
                write(logFD, $0.baseAddress! + offset, bytes.count - offset)
            }
            if wrote > 0 {
                offset += wrote
            } else if wrote < 0, errno == EINTR {
                continue
            } else {
                // Spec is silent: a full disk must not stop the sink, so the log write is
                // given up for this line and the sink still gets it.
                break
            }
        }
        if toSink { sink(line) }
    }

    private static func failure(_ action: String) -> AviaryError {
        AviaryError(
            .internal, message: "Aviary could not \(action): \(String(cString: strerror(errno))).")
    }
}

// MARK: Stop signal

/// Set once when a VM's driver reports that it stopped; waiters may be cancelled.
final class StopSignal: Sendable {
    private struct State {
        var value: VMDriverStop?
        var waiters: [Int: CheckedContinuation<VMDriverStop?, Never>] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    var value: VMDriverStop? { state.withLock { $0.value } }

    /// Sets the value once. Later calls do nothing.
    func set(_ value: VMDriverStop) {
        let waiters = state.withLock { state -> [CheckedContinuation<VMDriverStop?, Never>] in
            guard state.value == nil else { return [] }
            state.value = value
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: value) }
    }

    /// Waits for the value. Nil when the task is cancelled first.
    func wait() async -> VMDriverStop? {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<VMDriverStop?, Never>) in
                let ready = state.withLock { state -> VMDriverStop?? in
                    if let value = state.value { return .some(value) }
                    if Task.isCancelled { return .some(nil) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(returning: nil)
        }
    }
}

// MARK: VM manager

/// Starts and stops Linux VMs, records every state change in the `vms` table and cleans up
/// after each VM (spec 8.8, 8.11, 13.9, 13.12).
public actor VMManager {
    /// Spec 8.8 step 10: the wait between the `poweroff` message and the framework's `stop()`.
    public static let poweroffGrace: Duration = .seconds(10)
    /// Spec 13.12: a VM kept with `advanced.keepVM` is deleted 24 hours after it stops.
    public static let keepVMMicroseconds: EpochMicroseconds = 24 * 3600 * 1_000_000
    /// Spec is silent: the longest console line kept whole. 16 KiB.
    public static let maxConsoleLineBytes = 16 * 1024

    public static let diskFileName = "disk.raw"
    public static let efiVariablesFileName = "efi.vars"
    public static let consoleLogFileName = "console.log"
    /// An empty file in `vms/<vm-id>/` of a VM started with `advanced.keepVM`. The `vms` table
    /// has no column for the setting, so the restart reads it here and keeps the folder 24
    /// hours (spec 13.12) instead of deleting it.
    public static let keepVMMarkerName = "keep-vm"
    /// The folder of the workspace share inside `vms/<vm-id>/`.
    public static let shareFolderName = "share"

    private final class Entry {
        let id: VMID
        let role: LinuxVMRole
        let keepVM: Bool
        let folder: URL
        let disk: URL
        let reservation: MemoryReservation
        let console: ConsoleCapture
        let pair: NetworkSocketPair
        let network: any VMNetworkAttachment
        let driver: any VMDriver
        let channels: GuestChannels
        let signal: StopSignal
        let fault: VMFaultNote
        var started = false
        var pausedForDisk = false
        /// When the current pause for disk space began, on the manager's clock.
        var pausedSince: Duration?
        /// The length of the pauses for disk space that have ended.
        var pausedTotal: Duration = .zero
        var helloTask: Task<Void, Never>?
        var finishTask: Task<Result<VMStopReason, AviaryError>, Never>?

        init(
            id: VMID, role: LinuxVMRole, keepVM: Bool, folder: URL, disk: URL,
            reservation: MemoryReservation, console: ConsoleCapture, pair: NetworkSocketPair,
            network: any VMNetworkAttachment, driver: any VMDriver, channels: GuestChannels,
            signal: StopSignal, fault: VMFaultNote
        ) {
            self.id = id
            self.role = role
            self.keepVM = keepVM
            self.folder = folder
            self.disk = disk
            self.reservation = reservation
            self.console = console
            self.pair = pair
            self.network = network
            self.driver = driver
            self.channels = channels
            self.signal = signal
            self.fault = fault
        }
    }

    private let folder: DataFolder
    private let records: any VMRecordStore
    private let driverFactory: any VMDriverFactory
    private let config: LinuxConfig
    private let budget: MemoryBudget
    private let network: any VMNetworkAttacher
    private let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    private let clock: any TelemetryClock
    private let wallClock: @Sendable () -> EpochMicroseconds
    private let channelSettings: GuestChannelSettings
    private let events: @Sendable (VMManagerEvent) -> Void
    private var entries: [VMID: Entry] = [:]

    /// - Parameters:
    ///   - folder: the data folder; VMs live in its `vms/`, build disks in `images/.building/`.
    ///   - records: the `vms` table; `DatabaseVMRecords` in the daemon.
    ///   - driverFactory: `VirtualizationDriverFactory` in the daemon; a fake in tests.
    ///   - config: builds, inspects and validates each configuration (task 6).
    ///   - budget: the memory budget shared by every VM.
    ///   - network: what holds the host end of each VM's network socket pair.
    ///   - freeBytes: the free space of the data folder's volume, for the run minimum.
    ///   - clock: for the poweroff grace and the guest channels; stands still during sleep.
    ///   - wallClock: the times written to the `vms` table and the console log.
    public init(
        folder: DataFolder,
        records: any VMRecordStore,
        driverFactory: any VMDriverFactory = VirtualizationDriverFactory(),
        config: LinuxConfig = LinuxConfig(),
        budget: MemoryBudget = MemoryBudget(),
        network: any VMNetworkAttacher = DrainingNetworkAttacher(),
        freeBytes: (@Sendable () throws(AviaryError) -> UInt64)? = nil,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        wallClock: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        channelSettings: GuestChannelSettings = GuestChannelSettings(),
        events: @escaping @Sendable (VMManagerEvent) -> Void = { _ in }
    ) {
        self.folder = folder
        self.records = records
        self.driverFactory = driverFactory
        self.config = config
        self.budget = budget
        self.network = network
        if let freeBytes {
            self.freeBytes = freeBytes
        } else {
            let root = folder.root
            @Sendable func volumeFreeBytes() throws(AviaryError) -> UInt64 {
                try FreeSpace.freeBytes(at: root)
            }
            self.freeBytes = volumeFreeBytes
        }
        self.clock = clock
        self.wallClock = wallClock
        self.channelSettings = channelSettings
        self.events = events
    }

    /// The VMs this manager runs now.
    public var runningVMs: [VMID] { entries.keys.sorted() }

    /// The VMs paused because the disk is nearly full.
    public var pausedVMs: [VMID] { entries.values.filter(\.pausedForDisk).map(\.id).sorted() }

    // MARK: Start

    /// Starts a VM: reserves memory (waiting first in, first out), allocates the id and its row,
    /// clones the disk, builds and inspects the configuration, starts the VM, captures its
    /// console and opens the guest channels.
    ///
    /// Spec is silent: when a VM counts as running. The row says `booting` until the guest's
    /// `hello`, then `running`. There is no time limit on the `hello` (B18). On any failure everything made so far is removed again and
    /// the row, if one was written, says `stopped`.
    public func start(
        _ request: VMStartRequest, sinks: VMSinks = VMSinks()
    ) async throws(AviaryError) -> StartedVM {
        try checkRequest(request)
        // ADR 0007: no run below 5 GB. A build's check of 13 GB is its driver's (task 17).
        if request.role == .run {
            try FreeSpace.checkRun(freeBytes: try freeBytes())
        }
        let memory = LinuxConfig.clampedMemorySize(request.memorySize)
        let available = await budget.availableBytes
        let events = self.events
        let reservation = try await budget.reserve(memory) {
            events(.waitingForMemory(requested: memory, available: available))
        }

        var made = Made()
        do throws(AviaryError) {
            return try await launch(request, sinks: sinks, reservation: reservation, made: &made)
        } catch {
            // The cleanup runs in a task of its own, so a cancel of the caller's task (which
            // may be why the start failed) cannot refuse its record write. The row then never
            // stays `booting` with no VM behind it.
            let done = made
            await Task { await self.undo(done, reservation: reservation) }.value
            throw error
        }
    }

    /// What `start` has made so far, for the cleanup after a failure.
    private struct Made: Sendable {
        var id: VMID?
        var folder: URL?
        var clone: URL?
        var console: ConsoleCapture?
        var pair: NetworkSocketPair?
        var network: (any VMNetworkAttachment)?
        var driver: (any VMDriver)?
        var driverStarted = false
        var channels: GuestChannels?
    }

    private func launch(
        _ request: VMStartRequest, sinks: VMSinks, reservation: MemoryReservation,
        made: inout Made
    ) async throws(AviaryError) -> StartedVM {
        let createdAt = wallClock()
        let role = request.role
        let row = try await records.insertVM { id in
            VM(
                id: id, kind: role.isBuild ? .build : .run, imageId: request.imageId,
                guest: .linux, profile: request.profile, state: .booting, runId: request.runId,
                buildId: request.buildId?.rawValue, createdAt: createdAt)
        }
        let id = row.id
        made.id = id
        events(.state(id, .booting))

        let vmFolder = try vmFolder(id)
        try Self.makeFolder(vmFolder)
        made.folder = vmFolder
        if request.keepVM {
            try Self.writeKeepMarker(in: vmFolder)
        }

        // Spec is silent: a build VM's disk goes to the build folder (spec 8.4 step 3), and its
        // EFI variable store and console log to `vms/<vm-id>/` like any VM's, so the build
        // folder holds only what the build seals.
        let disk: URL
        if let buildId = request.buildId, role.isBuild {
            let buildFolder = folder.buildFolder(buildId)
            try Self.makeFolder(buildFolder, existingAllowed: true)
            disk = buildFolder.appendingPathComponent(Self.diskFileName, isDirectory: false)
        } else {
            disk = vmFolder.appendingPathComponent(Self.diskFileName, isDirectory: false)
        }
        try DiskOps.clone(from: request.sourceDisk, to: disk)
        made.clone = disk
        if let size = request.diskSize {
            try DiskOps.grow(file: disk, to: size)
        }

        let consoleLog = vmFolder.appendingPathComponent(Self.consoleLogFileName)
        let console = try ConsoleCapture(logFile: consoleLog, sink: sinks.console, now: wallClock)
        made.console = console

        let pair = try NetworkSocketPair()
        made.pair = pair
        let mac = VZMACAddress.randomLocallyAdministered()
        let attachment = try await network.attach(
            pair, vm: id, role: role, macAddress: mac.string)
        made.network = attachment

        // MC-2: only a run VM has a share. `checkRequest` has refused a build VM with one already.
        // The identity check runs just before the configuration, after the slow steps.
        var shareFolder: URL?
        if let share = request.share, role == .run {
            shareFolder = vmFolder.appendingPathComponent(Self.shareFolderName, isDirectory: true)
            try Self.makeFolder(shareFolder!)
            try share.verify()
        }

        let configuration = try config.make(
            LinuxVMRequest(
                role: role, cpuCount: request.cpuCount, memorySize: request.memorySize,
                rootDisk: disk,
                efiVariableStore: vmFolder.appendingPathComponent(Self.efiVariablesFileName),
                seedDisk: request.seedDisk, rosetta: request.rosetta, sharedFolder: shareFolder,
                consoleOutput: console.writeHandle, network: try pair.vmFileHandle(),
                macAddress: mac))
        console.note("aviaryd: \(id.rawValue) \(role.displayName): \(configuration.summary)")

        let signal = StopSignal()
        let driver = try driverFactory.makeDriver(for: configuration) { [weak self] stop in
            signal.set(stop)
            Task { await self?.driverReportedStop(id, stop) }
        }
        made.driver = driver

        let guestHandlers = sinks.guest
        let events = self.events
        var handlers = guestHandlers
        handlers.record = { record in
            events(.guest(id, record))
            guestHandlers.record(record)
        }
        // The notices of the guest channels (a guest agent restart, a stream cut short, lost
        // answers) are a line in the VM's console log, and go on to the caller's handler.
        handlers.notice = { [console] notice in
            console.logOnly("aviaryd: guest channels: \(notice.message)")
            guestHandlers.notice(notice)
        }
        let channels = GuestChannels(
            connector: driver.connector, settings: channelSettings, clock: clock,
            handlers: handlers, kind: role == .run ? .run : .build)
        made.channels = channels

        let fault = VMFaultNote()
        let entry = Entry(
            id: id, role: role, keepVM: request.keepVM, folder: vmFolder, disk: disk,
            reservation: reservation, console: console, pair: pair, network: attachment,
            driver: driver, channels: channels, signal: signal, fault: fault)
        entries[id] = entry

        try await driver.start()
        made.driverStarted = true
        entry.started = true
        try await records.updateVM(
            id: id, state: .booting, startedAt: wallClock(), stoppedAt: nil, deleteAfter: nil)
        await channels.start()
        entry.helloTask = Task { [weak self] in
            guard (try? await channels.waitForHello()) != nil else { return }
            await self?.markRunning(id)
        }
        if let stop = signal.value {
            // The VM stopped while it was starting; clean up as for any stop.
            driverReportedStop(id, stop)
        }
        return StartedVM(
            id: id, role: role, folder: vmFolder, disk: disk, consoleLog: consoleLog,
            channels: channels, machineIdentifier: configuration.machineIdentifier,
            macAddress: configuration.macAddress, shareFolder: shareFolder,
            configurationSummary: configuration.summary, faultNote: fault)
    }

    private func checkRequest(_ request: VMStartRequest) throws(AviaryError) {
        if request.share != nil, request.role.isBuild {
            throw AviaryError(
                .shareRefused, message: "A build VM never gets a shared folder (MC-2).")
        }
        switch (request.role.isBuild, request.buildId) {
        case (true, nil):
            throw AviaryError(.internal, message: "A build VM needs the id of its build.")
        case (false, _?):
            throw AviaryError(.internal, message: "Only a build VM belongs to a build.")
        default:
            return
        }
    }

    /// Removes what a failed start made, newest first.
    private func undo(_ made: Made, reservation: MemoryReservation) async {
        if let id = made.id { entries[id] = nil }
        if let channels = made.channels { await channels.close() }
        if let driver = made.driver, made.driverStarted {
            // A VM that started before a later step failed must not stay running.
            _ = try? await driver.stop()
        }
        made.console?.finish()
        if let network = made.network {
            await network.detach()
        } else {
            made.pair?.closeHostEnd()
        }
        made.pair?.closeVMEnd()
        await budget.release(reservation)
        if let clone = made.clone {
            // A build VM's clone lives in the build folder, outside the VM's folder.
            unlink(clone.path)
        }
        guard let id = made.id else { return }
        if let vmFolder = made.folder {
            try? DiskOps.deleteFolder(at: vmFolder)
        }
        do {
            try await records.updateVM(
                id: id, state: .stopped, startedAt: nil, stoppedAt: wallClock(), deleteAfter: nil)
            events(.state(id, .stopped))
        } catch {
            events(.cleanupFailed(id, error.message))
        }
    }

    private func markRunning(_ id: VMID) async {
        guard let entry = entries[id], entry.finishTask == nil else { return }
        do {
            try await records.updateVM(
                id: id, state: .running, startedAt: nil, stoppedAt: nil, deleteAfter: nil)
            events(.state(id, .running))
        } catch {
            events(.cleanupFailed(id, error.message))
        }
    }

    // MARK: Stop

    /// Stops a VM (spec 8.8 step 10): asks the guest to power off, waits 10 seconds, then calls
    /// the framework's `stop()`; closes the channels, the console and the network; returns the
    /// memory; deletes `vms/<vm-id>/`, or with `advanced.keepVM` keeps it and sets
    /// `deleteAfter` 24 hours later. A build VM's disk in the build folder is left for its
    /// build to seal or delete.
    ///
    /// Spec is silent: a paused VM cannot answer, so it is stopped at once.
    ///
    /// Stopping a VM that is already stopping waits for that stop. An unknown id is refused.
    ///
    /// Returns why the VM stopped: `.poweredOff` when the guest powered off by itself within the
    /// grace, `.error` when the framework stopped it with an error, `.forced` when the
    /// framework had to stop it. This is the only place that sends
    /// `poweroff`, so a caller that needs a clean power-off (a build, spec 8.4 step 8) reads
    /// the reason instead of asking the guest itself.
    @discardableResult
    public func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason {
        guard let entry = entries[id] else {
            throw AviaryError(.notFound, message: "No VM \(id.rawValue) runs here.")
        }
        let task: Task<Result<VMStopReason, AviaryError>, Never>
        if let running = entry.finishTask {
            task = running
        } else {
            task = Task { await self.performStop(entry) }
            entry.finishTask = task
        }
        return try await task.value.get()
    }

    /// Stops a VM because something outside the guest failed, such as the death of its
    /// `av-netstack` (ADR 0007, amendment B16). The stop is the one of `stop(_:)`, the same
    /// `poweroff` and grace, and joins a stop already under way.
    ///
    /// When `fault` comes before the VM has stopped, it is kept: `StartedVM.fault` returns it,
    /// `console.log` gets a line, and the stop never counts as clean. A guest that powers off
    /// within the grace still gives `.forced`, so a build never seals the disk of a VM whose
    /// steps may have lost the network. A fault that comes after the VM stopped is not kept:
    /// nothing in the VM could need the network any more. Only the first fault is kept.
    @discardableResult
    public func stop(_ id: VMID, fault: String) async throws(AviaryError) -> VMStopReason {
        guard let entry = entries[id] else {
            throw AviaryError(.notFound, message: "No VM \(id.rawValue) runs here.")
        }
        if entry.signal.value == nil, entry.fault.set(fault) {
            entry.console.logOnly("aviaryd: stopping \(id.rawValue): \(fault)")
        }
        return try await stop(id)
    }

    /// The fault VM `id` is being stopped for (see `stop(_:fault:)`), while it is known here.
    public func fault(of id: VMID) -> String? {
        entries[id]?.fault.message
    }

    /// Waits until the VM has stopped and been cleaned up. Returns at once for an unknown id.
    /// Has no time limit (B18).
    /// Returns early when the task is cancelled, or when a stop failed and the VM may still run.
    public func waitUntilStopped(_ id: VMID) async {
        while let entry = entries[id] {
            guard let stop = await entry.signal.wait() else { return }
            if entry.finishTask == nil { driverReportedStop(id, stop) }
            if let task = entry.finishTask {
                _ = await task.value
            } else {
                // Still inside `start`, which cleans up once the start returns.
                await Task.yield()
            }
            if entries[id] === entry, entry.started, entry.finishTask == nil { return }
        }
    }

    private func performStop(_ entry: Entry) async -> Result<VMStopReason, AviaryError> {
        do throws(AviaryError) {
            try await records.updateVM(
                id: entry.id, state: .stopping, startedAt: nil, stoppedAt: nil, deleteAfter: nil)
        } catch {
            entry.finishTask = nil
            return .failure(error)
        }
        events(.state(entry.id, .stopping))
        entry.helloTask?.cancel()

        let reason: VMStopReason
        if let stop = entry.signal.value {
            reason = Self.reason(stop)
        } else {
            let asked: Bool
            if entry.pausedForDisk {
                asked = false
            } else {
                do {
                    try await entry.channels.send(.poweroff)
                    asked = true
                } catch {
                    // Spec is silent: a guest that cannot be asked cannot answer, so the wait is
                    // skipped.
                    asked = false
                }
            }
            if asked, await waitForStop(entry.signal, grace: Self.poweroffGrace),
                let stop = entry.signal.value
            {
                // Only a guest that stopped by itself after `poweroff` powered off cleanly. A
                // framework error or a forced stop inside the grace keeps its own reason, so a
                // build never seals the disk of a VM that crashed while shutting down.
                reason = stop == .guestStopped ? .poweredOff : Self.reason(stop)
            } else if let stop = entry.signal.value {
                reason = Self.reason(stop)
            } else {
                do {
                    try await entry.driver.stop()
                } catch {
                    if entry.signal.value == nil {
                        // The VM may still run, so its folder stays. Restart recovery deletes
                        // it, since the row says `stopping`.
                        events(.cleanupFailed(entry.id, error.message))
                        entry.finishTask = nil
                        return .failure(error)
                    }
                }
                reason = .forced
            }
        }
        let outcome = Self.reason(reason, fault: entry.fault.message)
        await finish(entry, reason: outcome)
        return .success(outcome)
    }

    /// A stop asked for because of a fault is never a clean power-off (see `stop(_:fault:)`).
    static func reason(_ reason: VMStopReason, fault: String?) -> VMStopReason {
        guard fault != nil, reason == .poweredOff else { return reason }
        return .forced
    }

    /// True when the driver reports a stop within `grace`.
    private func waitForStop(_ signal: StopSignal, grace: Duration) async -> Bool {
        let clock = self.clock
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await signal.wait() != nil }
            group.addTask {
                try? await clock.sleep(for: grace)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first || signal.value != nil
        }
    }

    /// The driver reported a stop. A stop that nobody asked for is cleaned up here.
    private func driverReportedStop(_ id: VMID, _ stop: VMDriverStop) {
        guard let entry = entries[id] else { return }
        entry.signal.set(stop)
        guard entry.started, entry.finishTask == nil else { return }
        entry.finishTask = Task {
            let reason = Self.reason(stop)
            await self.finish(entry, reason: reason)
            return .success(reason)
        }
    }

    private static func reason(_ stop: VMDriverStop) -> VMStopReason {
        switch stop {
        case .guestStopped: return .guestStopped
        case .forced: return .forced
        case .error(let message): return .error(message)
        }
    }

    /// The cleanup after the VM has stopped.
    private func finish(_ entry: Entry, reason: VMStopReason) async {
        let id = entry.id
        entry.helloTask?.cancel()
        await entry.channels.close()
        entry.console.finish()
        await entry.network.detach()
        entry.pair.closeVMEnd()
        await budget.release(entry.reservation)

        let stoppedAt = wallClock()
        var deleteAfter: EpochMicroseconds?
        if entry.keepVM {
            deleteAfter = stoppedAt + Self.keepVMMicroseconds
        } else {
            do {
                try DiskOps.deleteFolder(at: entry.folder)
            } catch {
                // Spec is silent: the folder is left for the next sweep of expired folders.
                deleteAfter = stoppedAt
                events(.cleanupFailed(id, error.message))
            }
        }
        do {
            try await records.updateVM(
                id: id, state: .stopped, startedAt: nil, stoppedAt: stoppedAt,
                deleteAfter: deleteAfter)
            events(.state(id, .stopped))
        } catch {
            events(.cleanupFailed(id, error.message))
        }
        entries[id] = nil
        events(.stopped(id, reason))
    }

    // MARK: Pause for disk space

    /// Pauses every running VM that is not paused yet (ADR 0007: below 2 GB free). Returns the
    /// VMs paused now. Spec is silent: the `vms` table has no paused state, so the pause is
    /// recorded as a `paused` event with the message of ADR 0007. A VM that cannot be paused is reported and left running.
    public func pauseAll(reason message: String) async -> [VMID] {
        var paused: [VMID] = []
        for entry in entries.values.sorted(by: { $0.id < $1.id })
        where entry.started && !entry.pausedForDisk && entry.finishTask == nil {
            do {
                try await entry.driver.pause()
            } catch {
                events(.cleanupFailed(entry.id, error.message))
                continue
            }
            entry.pausedForDisk = true
            entry.pausedSince = clock.now()
            paused.append(entry.id)
            events(.paused(entry.id, message))
        }
        return paused
    }

    /// Resumes the VMs `pauseAll` paused. The heartbeat age starts again, so the pause is not
    /// read as a silent guest. Returns the VMs resumed now.
    public func resumeAfterDiskPause() async -> [VMID] {
        var resumed: [VMID] = []
        for entry in entries.values.sorted(by: { $0.id < $1.id })
        where entry.pausedForDisk && entry.finishTask == nil {
            do {
                try await entry.driver.resume()
            } catch {
                events(.cleanupFailed(entry.id, error.message))
                continue
            }
            entry.pausedForDisk = false
            if let since = entry.pausedSince {
                entry.pausedTotal += clock.now() - since
                entry.pausedSince = nil
            }
            await entry.channels.resetHeartbeat()
            resumed.append(entry.id)
            events(.resumed(entry.id))
        }
        return resumed
    }

    /// How long VM `id` has been paused for disk space so far, the pause that still lasts
    /// included, on the manager's clock. Zero for an unknown VM. A build's step clock stops
    /// while its VM is paused (ADR 0007 pauses VMs, it does not end them; B18).
    public func pausedTime(_ id: VMID) -> Duration {
        guard let entry = entries[id] else { return .zero }
        var total = entry.pausedTotal
        if let since = entry.pausedSince { total += clock.now() - since }
        return total
    }

    // MARK: Restart and sweeps

    /// At start-up, before any VM starts (spec 6.4): a VM lives only as long as the process that
    /// started it, so every VM a dead daemon left is marked stopped and its folder deleted.
    /// Then the folders of kept VMs whose 24 hours are over are deleted. Returns the VMs marked
    /// stopped.
    ///
    /// A VM started with `advanced.keepVM` (its folder holds `keepVMMarkerName`) keeps its
    /// folder, which is deleted 24 hours after the restart, as after any stop (spec 13.12).
    ///
    /// A build VM's disk in the build folder is the build's to clean (task 17).
    public func recoverAfterRestart() async throws(AviaryError) -> [VMID] {
        var recovered: [VMID] = []
        for vm in try await records.vmsLeftRunning() where entries[vm.id] == nil {
            let stoppedAt = wallClock()
            var deleteAfter: EpochMicroseconds?
            if let vmFolder = try? self.vmFolder(vm.id) {
                if Self.hasKeepMarker(in: vmFolder) {
                    deleteAfter = stoppedAt + Self.keepVMMicroseconds
                } else {
                    do {
                        try DiskOps.deleteFolder(at: vmFolder)
                    } catch {
                        events(.cleanupFailed(vm.id, error.message))
                    }
                }
            }
            try await records.updateVM(
                id: vm.id, state: .stopped, startedAt: nil, stoppedAt: stoppedAt,
                deleteAfter: deleteAfter)
            events(.state(vm.id, .stopped))
            recovered.append(vm.id)
        }
        _ = try await deleteExpiredFolders()
        return recovered
    }

    /// Deletes the folders of stopped VMs whose `deleteAfter` has passed (spec 13.12). Returns
    /// the VMs whose folder existed and was deleted.
    public func deleteExpiredFolders() async throws(AviaryError) -> [VMID] {
        var deleted: [VMID] = []
        for vm in try await records.vmsDue(forDeletionAt: wallClock()) {
            guard let vmFolder = try? self.vmFolder(vm.id),
                FileManager.default.fileExists(atPath: vmFolder.path)
            else { continue }
            do {
                try DiskOps.deleteFolder(at: vmFolder)
                deleted.append(vm.id)
            } catch {
                events(.cleanupFailed(vm.id, error.message))
            }
        }
        return deleted
    }

    // MARK: Folders

    private func vmFolder(_ id: VMID) throws(AviaryError) -> URL {
        do {
            return try folder.vmFolder(id)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "\(error)")
        }
    }

    /// Writes the empty `keepVMMarkerName` file into `folder`.
    public static func writeKeepMarker(in folder: URL) throws(AviaryError) {
        let path = folder.appendingPathComponent(keepVMMarkerName).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AviaryError(
                .internal,
                message: "Aviary could not mark \(folder.lastPathComponent) as kept: "
                    + "\(String(cString: strerror(errno))).")
        }
        close(fd)
    }

    /// True when `folder` holds the `keepVMMarkerName` file as a plain file.
    public static func hasKeepMarker(in folder: URL) -> Bool {
        var info = stat()
        let path = folder.appendingPathComponent(keepVMMarkerName).path
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Creates a folder with mode 0700. Spec 13.9: only `aviaryd` writes the data folder.
    private static func makeFolder(_ url: URL, existingAllowed: Bool = false) throws(AviaryError) {
        if mkdir(url.path, 0o700) == 0 { return }
        let code = errno
        if code == EEXIST, existingAllowed {
            var info = stat()
            if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR { return }
        }
        throw AviaryError(
            code == EEXIST ? .conflict : .internal,
            message: "Aviary could not create the folder \(url.path): "
                + "\(String(cString: strerror(code))).")
    }
}
