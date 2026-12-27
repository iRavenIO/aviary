import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Darwin
import Dispatch
import Foundation
import GRDB
import Synchronization
import Virtualization
import os

/// The VM part of the system log.
enum VMLog {
    static let log = AviaryLog.logger("vm")
}

// The VM manager, for run and
// build VMs alike.
//
// Nothing here assumes a coding agent in a terminal: a VM is a disk, a
// console, a network device and the guest channels. What runs inside is the caller's business.
//
// No timeout here ends a VM on its own. The guest channels
// report "no response from the VM" and the VM keeps running. Only `stop(_:)`, which the person
// or a build's step timeout asks for, ends a VM, and only its 10 second grace after the
// `poweroff` message leads to the framework's stop().
//
// Saved machine state is never used: every VM boots from a fresh clone.

// MARK: Requests and results

/// The workspace share of a run VM. The manager calls `verify()` just before it
/// builds the configuration, so the check and the share are not far apart in time.
///
/// The shared folder is never the verified root. It is always `vms/<vm-id>/share/` of the data
/// folder, which the manager makes; the run coordinator puts the workspace into it later. The
/// verified root is only checked here. The real type (`ShareRoot`) adopts this.
public protocol VerifiedShareFolder: Sendable {
    /// Throws when the identity of the verified root no longer holds. The start is then refused
    /// and nothing is shared.
    func verify() throws(AviaryError)
}

/// A stopped run VM whose kept disk a new VM takes over.
public struct KeptDisk: Sendable, Equatable, Hashable {
    /// The VM that holds the disk.
    public var vm: VMID
    /// The run that VM served.
    public var run: RunID

    public init(vm: VMID, run: RunID) {
        self.vm = vm
        self.run = run
    }
}

/// What to start.
public struct VMStartRequest: Sendable {
    /// Run, Golden Image build or base image build.
    public var role: LinuxVMRole
    /// The image version the VM boots from, or for a build VM the image it clones.
    public var imageId: AnyImageID
    /// The sealed RAW disk to clone.
    public var sourceDisk: URL
    /// The build a build VM belongs to. Required for build VMs, nil for runs.
    public var buildId: BuildID?
    /// Grow the clone to this many bytes (`image.disk`). Nil keeps its size.
    public var diskSize: UInt64?
    /// The cloud-init seed. Base builds only.
    public var seedDisk: URL?
    /// `image.rosetta` of the image (decides who gets the share).
    public var rosetta: Bool
    /// From the effective `run.vm` values, or Small for builds.
    public var cpuCount: Int
    /// Bytes. From the effective `run.vm` values, or Small for builds.
    public var memorySize: UInt64
    /// `advanced.keepVM`: keep the VM's folder 24 hours after it stops.
    public var keepVM: Bool
    /// The run the VM serves, for the `vms` row.
    public var runId: RunID?
    /// The resource profile for the `vms` row.
    public var profile: RecordJSON?
    /// A run VM or an image session VM with the workspace share: the manager verifies it,
    /// makes `vms/<vm-id>/share/` and shares that folder, read-write, with tag `share`. Refused
    /// for the other build VMs (`LinuxVMRole.mayShare`).
    public var share: (any VerifiedShareFolder)?
    /// Direct mount: the verified project root, shared as the entry `workspace` of
    /// the `share` device beside the VM's own `share/inbox`. Nil: the share is
    /// `vms/<vm-id>/share/` alone, as for an Isolated workspace run. Only with `share`, whose
    /// `verify()` checks this same folder just before the configuration is built.
    public var directRoot: URL?
    /// A Direct mount of several folders: the verified roots, shared as
    /// the entries `root0`, `root1`, ... of the `share` device beside the VM's own `inbox`.
    /// Empty: none. Not together with `directRoot`. Only with `share`, whose `verify()` checks
    /// all of these folders just before the configuration is built.
    public var directRoots: [URL]
    /// Local log: the run's project fails open, so a log failure never
    /// pauses this VM and a failed log never refuses its start. Fixed before the VM boots, so
    /// there is no window in which a failure could pause it.
    public var logExempt: Bool
    /// Boot from the kept disk of another VM instead of a clone of `sourceDisk`. Run VMs only.
    /// The disk is moved, so only one start gets it.
    public var takeOver: KeptDisk?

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
        share: (any VerifiedShareFolder)? = nil,
        directRoot: URL? = nil,
        directRoots: [URL] = [],
        logExempt: Bool = false,
        takeOver: KeptDisk? = nil
    ) {
        self.takeOver = takeOver
        self.logExempt = logExempt
        self.directRoots = directRoots
        self.directRoot = directRoot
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
    /// Told once when this start waits for memory, with the bytes it asks for and the bytes
    /// free when it began to wait. Runs on the manager; must return at once.
    public var waitingForMemory: (@Sendable (_ requested: UInt64, _ available: UInt64) -> Void)?

    public init(
        console: @escaping @Sendable (ConsoleLine) -> Void = { _ in },
        guest: GuestChannelHandlers = GuestChannelHandlers(),
        waitingForMemory: (@Sendable (_ requested: UInt64, _ available: UInt64) -> Void)? = nil
    ) {
        self.console = console
        self.guest = guest
        self.waitingForMemory = waitingForMemory
    }
}

/// A VM that started.
public struct StartedVM: Sendable {
    public let id: VMID
    public let role: LinuxVMRole
    /// `vms/<vm-id>/`: the EFI variable store, `console.log` and, for a run VM, the disk.
    public let folder: URL
    /// The VM's disk: `vms/<vm-id>/disk.raw`, or for a build VM
    /// `images/.building/<build-id>/disk.raw`.
    public let disk: URL
    public let consoleLog: URL
    /// The guest channels. The VM manager closes them when the VM stops.
    public let channels: GuestChannels
    /// The new generic machine identifier.
    public let machineIdentifier: Data
    public let macAddress: String
    /// `vms/<vm-id>/share/`, the folder behind the `share` device, when the request had a share.
    /// It is inside `folder`, so it goes with it.
    public let shareFolder: URL?
    /// The disk modes and the balloon, as written at the top of the console log.
    public let configurationSummary: String
    let faultNote: VMFaultNote

    /// Why something outside the guest stopped the VM, when `VMManager.stop(_:fault:)` asked
    /// for the stop before the VM had stopped. Nil otherwise. It stays readable after the VM is
    /// gone, so the VM's owner can say why it failed ("network gateway stopped").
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
    /// A request waits for memory (the run is Queued with this reason).
    case waitingForMemory(requested: UInt64, available: UInt64)
    /// A state written to the `vms` table.
    case state(VMID, VMState)
    /// A record of the VM's guest channels.
    case guest(VMID, GuestChannelRecord)
    /// The VM was paused, with the message (disk nearly full, or the Mac going to
    /// sleep). Sent only when the VM itself stops; a second reason for a paused VM sends nothing.
    case paused(VMID, String)
    /// The VM runs again: its last pause reason ended.
    case resumed(VMID)
    /// The VM stopped, and why.
    case stopped(VMID, VMStopReason)
    /// Something in a VM's cleanup failed. The message says what is left.
    case cleanupFailed(VMID, String)
}

/// The VMs paused now with their reasons, and the number of the last pause turn that ended
/// Every change to a VM's reasons happens in a pause turn, and the number
/// grows when a turn ends, so a reader can tell an older snapshot from a newer one and drop the
/// older. A snapshot read during a turn carries the number from before it; the turn's end
/// gives a newer one.
public struct VMPauseSnapshot: Sendable, Equatable {
    public var generation: UInt64
    /// The reasons of each paused VM. A VM that runs is not in it.
    public var reasons: [VMID: Set<VMPauseReason>]

    public init(generation: UInt64, reasons: [VMID: Set<VMPauseReason>]) {
        self.generation = generation
        self.reasons = reasons.filter { !$0.value.isEmpty }
    }

    /// The VMs paused now, for any reason.
    public var paused: Set<VMID> { Set(reasons.keys) }

    /// The VMs that have the reason `standby`.
    public var standby: Set<VMID> { Set(reasons.filter { $0.value.contains(.standby) }.keys) }
}

/// Why a VM is paused. A VM carries a set of them and runs only when
/// the set is empty, so a wake does not end a pause for disk space, and free space does not end
/// a pause for sleep.
public enum VMPauseReason: String, Sendable, Hashable, CaseIterable {
    /// Free space fell below 2 GB.
    case disk
    /// The Mac is going to sleep.
    case sleep
    /// The run is ending and its final checkpoint is being taken. Only
    /// `pauseForCheckpoint` adds it and nothing takes it away: the VM is stopped next.
    case checkpoint
    /// The run has been idle, or the person paused it. Only `pauseForStandby` adds
    /// it and only `resumeFromStandby` takes it away, so a wake or freed disk space never ends
    /// a standby, and the end of a standby never ends a pause for sleep or disk.
    case standby
    /// The log cannot be written. Only the log health adds it, and only its resume after
    /// a successful test commit takes it away: a wake, freed disk space or the end
    /// of a standby never ends it.
    case log
}

/// What one `pauseAll` or `resumeAll` did.
public struct VMPauseChange: Sendable, Equatable {
    /// The VMs that were paused (or resumed) now.
    public var changed: [VMID]
    /// The VMs whose driver refused, with the message. A VM whose pause failed runs on; a VM
    /// whose resume failed stays paused.
    public var failed: [VMID: String]

    public init(changed: [VMID] = [], failed: [VMID: String] = [:]) {
        self.changed = changed
        self.failed = failed
    }
}

// MARK: Records

/// The `vms` table, as the VM manager uses it.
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
    /// The row of one VM.
    func vm(id: VMID) async throws(AviaryError) -> VM?
    /// True when the run exists and its `vmDiskKept` is set.
    func runKeepsDisk(_ run: RunID) async throws(AviaryError) -> Bool
}

/// The real store: the Aviary database.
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
        VMLog.log.notice(
            "vm \(id.rawValue, privacy: .public) -> \(state.rawValue, privacy: .public)")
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

    public func vm(id: VMID) async throws(AviaryError) -> VM? {
        try await Self.mapped("read the VM") {
            try await database.read { db in try db.vm(id: id) }
        }
    }

    public func runKeepsDisk(_ run: RunID) async throws(AviaryError) -> Bool {
        try await Self.mapped("read the run") {
            try await database.read { db in try db.run(id: run)?.vmDiskKept ?? false }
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

/// What sits at the host end of a VM's network socket pair.
public protocol VMNetworkAttacher: Sendable {
    /// Takes the host end of `pair` before the VM starts. An attacher that hands the end to a
    /// helper calls `pair.closeHostEnd()` once the helper runs.
    func attach(
        _ pair: NetworkSocketPair, vm: VMID, role: LinuxVMRole, macAddress: String
    ) async throws(AviaryError) -> any VMNetworkAttachment
}

/// A network attachment of one VM, ended after the VM stops.
public protocol VMNetworkAttachment: Sendable {
    func detach() async
}

/// `aviaryd` holds the host end and reads and drops every frame, so the VM has
/// a network device and no network. `BuildNetwork` brings `av-netstack` for
/// VMs as another attacher.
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

/// Reads a VM's console into `console.log`, with timestamps, and into
/// a sink.
///
/// The console pipe's read end is non-blocking and read on the capture's own queue, so a guest
/// that writes a lot never blocks a Swift concurrency thread. Spec is silent on a line limit;
/// a line longer than `VMManager.maxConsoleLineBytes` is cut there, so a guest cannot make
/// `aviaryd` hold an unbounded line (the daemon reads VM output).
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
                // A full disk must not stop the sink, so the log write is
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
/// after each VM.
public actor VMManager {
    /// The wait between the `poweroff` message and the framework's `stop()`.
    public static let poweroffGrace: Duration = .seconds(10)
    /// A VM kept with `advanced.keepVM` is deleted 24 hours after it stops.
    public static let keepVMMicroseconds: EpochMicroseconds = 24 * 3600 * 1_000_000
    /// The longest console line kept whole. 16 KiB.
    public static let maxConsoleLineBytes = 16 * 1024

    public static let diskFileName = "disk.raw"
    public static let efiVariablesFileName = "efi.vars"
    public static let consoleLogFileName = "console.log"
    /// An empty file in `vms/<vm-id>/` of a VM started with `advanced.keepVM`. The `vms` table
    /// has no column for the setting, so the restart reads it here and keeps the folder 24
    /// hours instead of deleting it.
    public static let keepVMMarkerName = "keep-vm"
    /// The guest protocol of the hello, written by the host in `vms/<vm-id>/` (never in the
    /// shared folder). A kept disk is taken over only from `GuestProtocol.firstKeptDiskProtocol`.
    public static let guestProtocolFileName = "guest-protocol"
    /// The folder of the workspace share inside `vms/<vm-id>/`.
    public static let shareFolderName = "share"

    private final class Entry {
        let id: VMID
        let role: LinuxVMRole
        /// True too for a taken over disk until the guest said hello, so that a disk which
        /// does not come up is not deleted with its VM.
        var keepVM: Bool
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
        /// A log failure leaves this VM alone (`VMStartRequest.logExempt`).
        var logExempt = false
        /// Why the VM is paused. Empty while it runs.
        var pauseReasons: Set<VMPauseReason> = []
        var isPaused: Bool { !pauseReasons.isEmpty }
        /// When the current pause began, on the manager's clock.
        var pausedSince: Duration?
        /// The length of the pauses that have ended.
        var pausedTotal: Duration = .zero
        /// True while a driver pause or resume that passed its limit has not returned. The
        /// driver is not asked again until it does.
        var callOut = false
        /// How many times `pauseAll` asked this VM to pause for
        /// each reason, the asks it skipped because the VM held the reason already included.
        var pauseCounts: [VMPauseReason: Int] = [:]
        /// The value of `pauseCounts` for each reason when `resumeAll` last asked for it.
        var resumeAskedAt: [VMPauseReason: Int] = [:]
        var helloTask: Task<Void, Never>?

        /// True when the last ask for `reason` was a resume, or there was no ask: no pause of
        /// that reason came after the last resume. When a newer pause and then a
        /// newer resume both came while a resume was out, the newest ask wins and the VM runs.
        func wantsToRun(_ reason: VMPauseReason) -> Bool {
            resumeAskedAt[reason, default: 0] == pauseCounts[reason, default: 0]
        }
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
    /// The points of a disk takeover. Tests stop a start at one of them, as a crash would.
    enum TakeOverStep: CaseIterable, Sendable { case prepared, moved, started }
    private var takeOverStep: (@Sendable (TakeOverStep) async -> Void)?
    func onTakeOverStep(_ hook: @escaping @Sendable (TakeOverStep) async -> Void) {
        takeOverStep = hook
    }
    /// the message of the log pause while one is in force (set by `pauseAll` for the
    /// reason `log`, cleared when every VM resumes from it). While it is set, a run VM that is
    /// not exempt is not started, and one that was still booting at the failure is refused.
    private var logHold: String?
    /// True while a `pauseAll` or `resumeAll` runs. They take turns, first come first served,
    /// so a wake never resumes a VM whose pause for sleep is still under way.
    private var pausing = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    /// Told after a driver pause or resume that passed its limit has landed. Set once by whoever keeps the run states.
    private var lateLandingHandler: (@Sendable () -> Void)?
    /// Grows by one each time a pause turn ends.
    private var pauseGeneration: UInt64 = 1

    /// - Parameters:
    ///   - folder: the data folder; VMs live in its `vms/`, build disks in `images/.building/`.
    ///   - records: the `vms` table; `DatabaseVMRecords` in the daemon.
    ///   - driverFactory: `VirtualizationDriverFactory` in the daemon; a fake in tests.
    ///   - config: builds, inspects and validates each configuration.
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

    /// Whether a VM of `memorySize` bytes would get its memory now, beside the running, warm and
    /// build VMs, and how much of the budget is free. Read only: it reserves nothing. The size
    /// is clamped as `start` clamps it.
    public func memoryCheck(_ memorySize: UInt64) async -> MemoryCheck {
        await budget.check(LinuxConfig.clampedMemorySize(memorySize))
    }

    /// The VMs paused now, for any reason.
    public var pausedVMs: [VMID] { entries.values.filter(\.isPaused).map(\.id).sorted() }

    /// The paused VMs and their reasons, with the number of the last pause turn that ended.
    public var pauseSnapshot: VMPauseSnapshot {
        VMPauseSnapshot(
            generation: pauseGeneration,
            reasons: entries.filter { $0.value.isPaused }.mapValues(\.pauseReasons))
    }

    /// Why VM `id` is paused. Empty while it runs, and for an unknown VM.
    public func pauseReasons(of id: VMID) -> Set<VMPauseReason> {
        entries[id]?.pauseReasons ?? []
    }

    /// `handler` is told each time a driver pause or resume that
    /// passed its limit lands, and after each new try of a resume it caused, so the run states
    /// can follow `pausedVMs`. It runs on the manager, never on a driver call's task, and must
    /// return at once. A second call replaces the first handler.
    public func onLateLanding(_ handler: @escaping @Sendable () -> Void) {
        lateLandingHandler = handler
    }

    /// True once `onLateLanding` was called; for tests.
    var hasLateLandingHandler: Bool { lateLandingHandler != nil }

    /// Tells the late landing handler, if there is one.
    func noteLateLanding() {
        lateLandingHandler?()
    }

    /// The time since VM `id`'s last heartbeat (or its last reset), on the manager's clock.
    /// `nil` for an unknown VM and before either.
    public func heartbeatAge(_ id: VMID) async -> Duration? {
        guard let entry = entries[id] else { return nil }
        return await entry.channels.heartbeatAge()
    }

    // MARK: Start

    /// Starts a VM: reserves memory (waiting first in, first out), allocates the id and its row,
    /// clones the disk, builds and inspects the configuration, starts the VM, captures its
    /// console and opens the guest channels.
    ///
    /// When a VM counts as running. The row says `booting` until the guest's
    /// `hello`, then `running`. There is no time limit on the `hello`. On any failure everything made so far is removed again and
    /// the row, if one was written, says `stopped`.
    public func start(
        _ request: VMStartRequest, sinks: VMSinks = VMSinks()
    ) async throws(AviaryError) -> StartedVM {
        try checkRequest(request)
        try refuseWhileLogFailed(request)
        // No run below 5 GB. A build's check of 13 GB is its driver's.
        if request.role == .run {
            try FreeSpace.checkRun(freeBytes: try freeBytes())
        }
        let memory = LinuxConfig.clampedMemorySize(request.memorySize)
        let available = await budget.availableBytes
        let events = self.events
        let waiting = sinks.waitingForMemory
        let reservation = try await budget.reserve(memory) {
            events(.waitingForMemory(requested: memory, available: available))
            waiting?(memory, available)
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
        /// Where a taken over disk came from, and where it is now. It is never unlinked.
        var taken: (source: URL, disk: URL)?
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

        // A build VM's disk goes to the build folder, and its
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
        var takenFolder: URL?
        if let kept = request.takeOver {
            let source = try await keptDisk(kept, for: request)
            // The note goes first: once the disk is here it can be taken again.
            try Self.writeGuestProtocol(source.guestProtocol, in: vmFolder)
            await takeOverStep?(.prepared)
            // No suspension between here and the move; rename gives the disk to one taker.
            try DiskOps.moveDisk(from: source.disk, to: disk, inside: folder.root)
            made.taken = (source.disk, disk)
            takenFolder = source.disk.deletingLastPathComponent()
            await takeOverStep?(.moved)
        } else {
            try DiskOps.clone(from: request.sourceDisk, to: disk)
            made.clone = disk
        }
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

        // Only a run VM and an image session VM have a share. `checkRequest` has refused
        // any other build VM with one already. The identity check runs just before the
        // configuration, after the slow steps.
        var shareFolder: URL?
        if let share = request.share, role.mayShare {
            shareFolder = vmFolder.appendingPathComponent(Self.shareFolderName, isDirectory: true)
            try Self.makeFolder(shareFolder!)
            if request.directRoot != nil || !request.directRoots.isEmpty {
                // The project is its own entry; the VM's inbox stays in its folder.
                for name in LinuxConfig.directOwnEntries {
                    try Self.makeFolder(
                        shareFolder!.appendingPathComponent(name, isDirectory: true))
                }
            }
            try share.verify()
        }

        let configuration = try config.make(
            LinuxVMRequest(
                role: role, cpuCount: request.cpuCount, memorySize: request.memorySize,
                rootDisk: disk,
                efiVariableStore: vmFolder.appendingPathComponent(Self.efiVariablesFileName),
                seedDisk: request.seedDisk, rosetta: request.rosetta, sharedFolder: shareFolder,
                directWorkspace: shareFolder == nil ? nil : request.directRoot,
                directRoots: shareFolder == nil ? [] : request.directRoots,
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
            handlers: handlers, kind: Self.guestKind(of: role))
        made.channels = channels

        let fault = VMFaultNote()
        let entry = Entry(
            id: id, role: role, keepVM: request.keepVM || request.takeOver != nil, folder: vmFolder,
            disk: disk,
            reservation: reservation, console: console, pair: pair, network: attachment,
            driver: driver, channels: channels, signal: signal, fault: fault)
        entries[id] = entry

        entry.logExempt = request.logExempt
        try await driver.start()
        made.driverStarted = true
        entry.started = true
        // the log failed while this VM was booting, so `pauseAll` skipped it. It is
        // refused, and the start's own clean-up stops it.
        try refuseWhileLogFailed(request)
        try await records.updateVM(
            id: id, state: .booting, startedAt: wallClock(), stoppedAt: nil, deleteAfter: nil)
        await channels.start()
        let keepVM = request.keepVM
        entry.helloTask = Task { [weak self] in
            guard let hello = try? await channels.waitForHello() else { return }
            await self?.markRunning(id, guestProtocol: hello.protocolNumber, keepVM: keepVM)
        }
        if let stop = signal.value {
            // The VM stopped while it was starting; clean up as for any stop.
            driverReportedStop(id, stop)
        }
        if takenFolder != nil { await takeOverStep?(.started) }
        // The new VM owns the disk; what is left of the source is of no use.
        if let takenFolder, !Self.hasKeepMarker(in: takenFolder) {
            do {
                try DiskOps.deleteFolder(at: takenFolder, inside: folder.root)
            } catch {
                events(.cleanupFailed(id, error.message))
            }
        }
        return StartedVM(
            id: id, role: role, folder: vmFolder, disk: disk, consoleLog: consoleLog,
            channels: channels, machineIdentifier: configuration.machineIdentifier,
            macAddress: configuration.macAddress, shareFolder: shareFolder,
            configurationSummary: configuration.summary, faultNote: fault)
    }

    /// Refuses when this Mac has no Rosetta for Linux VMs. A run asks before it takes an earlier
    /// run's disk or builds an image; `LinuxConfig.make` asks again for each VM with the share.
    public nonisolated func checkRosetta() throws(AviaryError) {
        try config.checkRosettaInstalled()
    }

    private func checkRequest(_ request: VMStartRequest) throws(AviaryError) {
        if request.directRoot != nil || !request.directRoots.isEmpty,
            request.share == nil || request.role != .run
        {
            throw AviaryError(
                .shareRefused, message: "Only a run VM with a verified share gets a Direct mount.")
        }
        if request.directRoot != nil, !request.directRoots.isEmpty {
            throw AviaryError(
                .shareRefused,
                message: "A Direct mount has one project root or several folders, not both.")
        }
        if request.directRoots.count > ConfigureRun.maxDirectRoots {
            throw AviaryError(
                .shareRefused,
                message: "A Direct mount shares at most \(ConfigureRun.maxDirectRoots) folders.")
        }
        if request.takeOver != nil, request.role != .run || request.runId == nil {
            throw AviaryError(
                .invalidState, message: "Only the VM of a run takes over a kept disk.")
        }
        if request.share != nil, !request.role.mayShare {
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
        if let taken = made.taken {
            // The only copy goes back. If it cannot, this folder stays.
            do {
                try Self.makeFolder(
                    taken.source.deletingLastPathComponent(), existingAllowed: true)
                try DiskOps.moveDisk(from: taken.disk, to: taken.source, inside: folder.root)
            } catch {
                events(.cleanupFailed(id, error.message))
                do {
                    let now = wallClock()
                    try await records.updateVM(
                        id: id, state: .stopped, startedAt: nil, stoppedAt: now,
                        deleteAfter: now + Self.keepVMMicroseconds)
                    events(.state(id, .stopped))
                } catch {
                    events(.cleanupFailed(id, error.message))
                }
                return
            }
        }
        if let vmFolder = made.folder {
            try? DiskOps.deleteFolder(at: vmFolder, inside: folder.root)
        }
        do {
            try await records.updateVM(
                id: id, state: .stopped, startedAt: nil, stoppedAt: wallClock(), deleteAfter: nil)
            events(.state(id, .stopped))
        } catch {
            events(.cleanupFailed(id, error.message))
        }
    }

    private func markRunning(_ id: VMID, guestProtocol: Int, keepVM: Bool) async {
        guard let entry = entries[id], entry.finishTask == nil else { return }
        // The guest came up: a taken over disk is from now on a VM's disk like any other.
        entry.keepVM = keepVM
        try? Self.writeGuestProtocol(guestProtocol, in: entry.folder)
        do {
            try await records.updateVM(
                id: id, state: .running, startedAt: nil, stoppedAt: nil, deleteAfter: nil)
            events(.state(id, .running))
        } catch {
            events(.cleanupFailed(id, error.message))
        }
    }

    // MARK: Stop

    /// Stops a VM: asks the guest to power off, waits 10 seconds, then calls
    /// the framework's `stop()`; closes the channels, the console and the network; returns the
    /// memory; deletes `vms/<vm-id>/`, or with `advanced.keepVM` keeps it and sets
    /// `deleteAfter` 24 hours later. A build VM's disk in the build folder is left for its
    /// build to seal or delete.
    ///
    /// A paused VM cannot answer, so it is stopped at once.
    ///
    /// Stopping a VM that is already stopping waits for that stop. An unknown id is refused.
    ///
    /// Returns why the VM stopped: `.poweredOff` when the guest powered off by itself within the
    /// grace, `.error` when the framework stopped it with an error, `.forced` when the
    /// framework had to stop it. This is the only place that sends
    /// `poweroff`, so a caller that needs a clean power-off (a build) reads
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
    /// `av-netstack`. The stop is the one of `stop(_:)`, the same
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
            VMLog.log.error(
                "vm \(id.rawValue, privacy: .public) stopping for a fault: \(fault, privacy: .public)"
            )
        }
        return try await stop(id)
    }

    /// The fault VM `id` is being stopped for (see `stop(_:fault:)`), while it is known here.
    public func fault(of id: VMID) -> String? {
        entries[id]?.fault.message
    }

    /// Waits until the VM has stopped and been cleaned up. Returns at once for an unknown id.
    /// Has no time limit.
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
            if entry.isPaused {
                asked = false
            } else {
                do {
                    try await entry.channels.send(.poweroff)
                    asked = true
                } catch {
                    // A guest that cannot be asked cannot answer, so the wait is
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

    /// The kind of guest channels of a role: an image session VM may open shells, the other
    /// build VMs may not.
    static func guestKind(of role: LinuxVMRole) -> GuestVMKind {
        switch role {
        case .run: .run
        case .imageSession: .session
        case .goldenBuild, .baseBuild: .build
        }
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
                try DiskOps.deleteFolder(at: entry.folder, inside: folder.root)
            } catch {
                // The folder is left for the next sweep of expired folders.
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

    // MARK: Pause

    /// Pauses every running VM for disk space (below 2 GB free). Returns the VMs
    /// paused now. The `vms` table has no paused state, so the pause is
    /// recorded as a `paused` event with the message. A VM that cannot be paused is
    /// reported and left running.
    public func pauseAll(reason message: String) async -> [VMID] {
        await pauseAll(reason: .disk, message: message).changed
    }

    /// Resumes the VMs paused for disk space, unless they are also paused for another reason.
    /// The heartbeat age starts again, so the pause is not read as a silent guest. Returns the
    /// VMs resumed now.
    public func resumeAfterDiskPause() async -> [VMID] {
        await resumeAll(reason: .disk).changed
    }

    /// Each driver pause and each driver resume has its own limit of
    /// 15 seconds, under the 20 seconds of the sleep watch. A call past it counts as failed. A
    /// starting value, not a configuration key.
    public static let driverCallLimit: Duration = .seconds(15)

    /// A resume that failed is tried again 3 more times, for sleep
    /// and for disk space. A starting value, not a configuration key.
    public static let resumeRetries = 3

    /// The wait before each new try of a failed resume, on the
    /// manager's clock. A starting value, not a configuration key.
    public static let resumeRetryDelay: Duration = .seconds(2)

    /// `resumeAll(reason:)`, tried again up to `resumeRetries` more times, `resumeRetryDelay`
    /// apart, while a resume failed. `goOn` is asked before each new try;
    /// when it says no, the tries end. Returns every VM resumed over all the tries, and the
    /// failures of the last try: those VMs keep the reason and stay paused.
    public func resumeAllRetrying(
        reason: VMPauseReason, goOn: @Sendable () -> Bool = { true }
    ) async -> VMPauseChange {
        var change = await resumeAll(reason: reason)
        var tries = 0
        while !change.failed.isEmpty, tries < Self.resumeRetries, goOn() {
            tries += 1
            do {
                try await clock.sleep(for: Self.resumeRetryDelay)
            } catch {
                break
            }
            let next = await resumeAll(reason: reason)
            change = VMPauseChange(
                changed: (change.changed + next.changed).sorted(), failed: next.failed)
        }
        return change
    }

    /// A run VM of a project that fails closed is not started while the log is
    /// failed. Builds and exempt VMs are not held.
    private func refuseWhileLogFailed(_ request: VMStartRequest) throws(AviaryError) {
        guard let hold = logHold, request.role == .run, !request.logExempt else { return }
        throw AviaryError(
            .invalidState,
            message: "No run starts while the log of Aviary cannot be written. \(hold)")
    }

    /// Adds `reason` to every running VM that does not have it yet. A VM that was running is
    /// paused now, and a `paused` event with `message` records it; a VM paused for another
    /// reason only gains this one. The drivers are asked together, and each VM gains the reason
    /// as soon as its own pause returns, so one pause that hangs does not hold up the others. A
    /// pause that fails, or does not return within `driverCallLimit`, is reported as
    /// `cleanupFailed`, the VM runs on and does not gain the reason. A pause that returns after
    /// its limit is undone: the VM is resumed. The VMs in `sparing` are left
    /// alone (a run whose project turned `failClosed` off is not paused for the log).
    public func pauseAll(
        reason: VMPauseReason, message: String, sparing: Set<VMID> = []
    ) async -> VMPauseChange {
        VMLog.log.notice(
            "vm pause all, reason \(String(describing: reason), privacy: .public): \(message, privacy: .public)"
        )
        await takePauseTurn()
        defer { endPauseTurn() }
        if reason == .log { logHold = message }
        var change = VMPauseChange()
        var targets: [Entry] = []
        // Accepted and left: a VM still starting, or
        // stopping, at this moment is not paused. For the reason `log` a VM still starting is
        // refused when its start ends.
        for entry in entries.values.sorted(by: { $0.id < $1.id })
        where entry.started && entry.finishTask == nil && !sparing.contains(entry.id)
            && !(reason == .log && entry.logExempt)
        {
            // Every ask counts, also one skipped below, so a
            // resume that lands late can see that a newer pause of its reason came in.
            entry.pauseCounts[reason, default: 0] += 1
            if entry.pauseReasons.contains(reason) { continue }
            if entry.isPaused {
                // Accepted and left: the VM only gains
                // the reason, and no new `paused` event names it.
                entry.pauseReasons.insert(reason)
            } else if entry.callOut {
                fail(entry, Self.busyMessage, into: &change)
            } else {
                targets.append(entry)
            }
        }
        await callDrivers(targets, .pause, reason: reason) { entry, outcome in
            switch outcome {
            case .done:
                entry.pauseReasons.insert(reason)
                entry.pausedSince = clock.now()
                change.changed.append(entry.id)
                events(.paused(entry.id, message))
            case .failed(let failure):
                fail(entry, failure, into: &change)
            case .timedOut:
                entry.callOut = true
                fail(entry, Self.lateMessage(.pause), into: &change)
            }
        }
        change.changed.sort()
        return change
    }

    /// Takes `reason` away from every VM that has it. A VM left with no reason resumes, its
    /// heartbeat age starts again and a `resumed` event records it; a VM with another reason
    /// stays paused. A resume that fails, or does not return within `driverCallLimit`, is
    /// reported as `cleanupFailed` and the VM keeps the reason, so it stays paused; the caller
    /// may try again.
    public func resumeAll(reason: VMPauseReason) async -> VMPauseChange {
        VMLog.log.notice("vm resume all, reason \(String(describing: reason), privacy: .public)")
        return await resumeAll(reason: reason, only: nil)
    }

    /// `resumeAll(reason:)`, or with `only` a new try for that VM alone after a late resume
    /// failed. A new try is not an ask: it acts only while the VM is still meant to run, that
    /// is while no pause of `reason` came after the last ask to resume.
    private func resumeAll(reason: VMPauseReason, only: VMID?) async -> VMPauseChange {
        await takePauseTurn()
        defer { endPauseTurn() }
        if reason == .log, only == nil { logHold = nil }
        var change = VMPauseChange()
        var targets: [Entry] = []
        for entry in entries.values.sorted(by: { $0.id < $1.id }) where entry.finishTask == nil {
            if let only {
                guard entry.id == only, entry.wantsToRun(reason) else { continue }
            } else {
                entry.resumeAskedAt[reason] = entry.pauseCounts[reason, default: 0]
            }
            guard entry.pauseReasons.contains(reason) else { continue }
            entry.pauseReasons.remove(reason)
            guard !entry.isPaused else { continue }
            if entry.callOut {
                entry.pauseReasons.insert(reason)
                fail(entry, Self.busyMessage, into: &change)
            } else {
                targets.append(entry)
            }
        }
        await callDrivers(targets, .resume, reason: reason) { entry, outcome in
            switch outcome {
            case .done:
                await resumed(entry)
                change.changed.append(entry.id)
            case .failed(let failure):
                entry.pauseReasons.insert(reason)
                fail(entry, failure, into: &change)
            case .timedOut:
                entry.pauseReasons.insert(reason)
                entry.callOut = true
                fail(entry, Self.lateMessage(.resume), into: &change)
            }
        }
        change.changed.sort()
        return change
    }

    /// Spec is silent on the wording: the `paused` event of a VM paused for its checkpoint.
    static let checkpointMessage = "Paused for the run's final checkpoint."

    /// Pauses VM `id` for its run's final checkpoint, under the rules of
    /// `pauseAll`: the pause takes its turn with the others, and the VM gains the reason
    /// `checkpoint`. A VM paused for another reason already only gains it. No call takes the
    /// reason away, so a wake or freed disk space never resumes the VM; the caller stops it
    /// next. Throws, with the VM running on and without the reason, for an unknown VM, a VM
    /// not started yet or being stopped, a VM whose earlier pause or resume has not returned,
    /// and a pause that fails or passes `driverCallLimit`. A pause that lands after its limit
    /// is undone, as for `pauseAll`.
    public func pauseForCheckpoint(_ id: VMID) async throws(AviaryError) {
        try await pauseOne(id, reason: .checkpoint, message: Self.checkpointMessage)
    }

    /// Spec is silent on the wording: the `paused` event of a VM put on standby.
    static let standbyMessage = "Paused on standby: the run was idle or paused by hand."

    /// Pauses VM `id` on standby, under the rules of `pauseForCheckpoint`. A VM paused
    /// for another reason only gains `standby`; a VM that has it already is left as it is.
    /// Throws, with the VM running on and without the reason, for an unknown VM, a VM not
    /// started yet or being stopped, a VM whose earlier pause or resume has not returned, and a
    /// pause that fails or passes `driverCallLimit`.
    public func pauseForStandby(_ id: VMID) async throws(AviaryError) {
        try await pauseOne(id, reason: .standby, message: Self.standbyMessage)
    }

    /// Takes `standby` away from VM `id`. The VM resumes when it has no other reason; a
    /// pause for sleep, disk or a checkpoint stays. Returns true when the VM runs now. Throws
    /// for an unknown VM or one being stopped, and when the driver's resume fails or passes
    /// `driverCallLimit`: the VM then keeps `standby` and stays paused, so the caller may try
    /// again.
    @discardableResult
    public func resumeFromStandby(_ id: VMID) async throws(AviaryError) -> Bool {
        let reason = VMPauseReason.standby
        await takePauseTurn()
        defer { endPauseTurn() }
        guard let entry = entries[id] else {
            throw AviaryError(.notFound, message: "No VM \(id.rawValue) runs here.")
        }
        guard entry.finishTask == nil else {
            throw AviaryError(
                .invalidState, message: "VM \(id.rawValue) is stopping, so it was not resumed.")
        }
        entry.resumeAskedAt[reason] = entry.pauseCounts[reason, default: 0]
        guard entry.pauseReasons.contains(reason) else { return !entry.isPaused }
        entry.pauseReasons.remove(reason)
        guard !entry.isPaused else { return false }
        if entry.callOut {
            entry.pauseReasons.insert(reason)
            var ignored = VMPauseChange()
            fail(entry, Self.busyMessage, into: &ignored)
            throw AviaryError(.invalidState, message: Self.busyMessage)
        }
        var failure: String?
        await callDrivers([entry], .resume, reason: reason) { entry, outcome in
            var ignored = VMPauseChange()
            switch outcome {
            case .done:
                await resumed(entry)
            case .failed(let message):
                entry.pauseReasons.insert(reason)
                failure = message
                fail(entry, message, into: &ignored)
            case .timedOut:
                entry.pauseReasons.insert(reason)
                entry.callOut = true
                failure = Self.lateMessage(.resume)
                fail(entry, Self.lateMessage(.resume), into: &ignored)
            }
        }
        if let failure {
            throw AviaryError(.internal, message: failure)
        }
        return true
    }

    /// Pauses one VM for `reason`; see `pauseForCheckpoint`.
    private func pauseOne(
        _ id: VMID, reason: VMPauseReason, message: String
    ) async throws(AviaryError) {
        await takePauseTurn()
        defer { endPauseTurn() }
        guard let entry = entries[id] else {
            throw AviaryError(.notFound, message: "No VM \(id.rawValue) runs here.")
        }
        guard entry.started, entry.finishTask == nil else {
            throw AviaryError(
                .invalidState,
                message: "VM \(id.rawValue) is starting or stopping, so it was not paused.")
        }
        entry.pauseCounts[reason, default: 0] += 1
        if entry.pauseReasons.contains(reason) { return }
        // Stricter than `pauseAll`: a driver call still out may be a resume that lands during
        // the clone, so the VM is refused even when its reasons say paused, and gets stopped.
        if entry.callOut {
            var ignored = VMPauseChange()
            fail(entry, Self.busyMessage, into: &ignored)
            throw AviaryError(.invalidState, message: Self.busyMessage)
        }
        if entry.isPaused {
            entry.pauseReasons.insert(reason)
            return
        }
        var failure: String?
        await callDrivers([entry], .pause, reason: reason) { entry, outcome in
            var ignored = VMPauseChange()
            switch outcome {
            case .done:
                entry.pauseReasons.insert(reason)
                entry.pausedSince = clock.now()
                events(.paused(entry.id, message))
            case .failed(let message):
                failure = message
                fail(entry, message, into: &ignored)
            case .timedOut:
                entry.callOut = true
                failure = Self.lateMessage(.pause)
                fail(entry, Self.lateMessage(.pause), into: &ignored)
            }
        }
        if let failure {
            throw AviaryError(.internal, message: failure)
        }
    }

    /// What one driver pause or resume did.
    private enum CallOutcome: Sendable {
        case done
        case failed(String)
        /// The call did not return within `driverCallLimit`. It may still return later.
        case timedOut
    }

    private enum PauseCall: Sendable {
        case pause
        case resume
    }

    /// Spec is silent on the wording of these two messages.
    private static let busyMessage =
        "The VM has not answered an earlier pause or resume yet, so it was not asked again."

    private static func lateMessage(_ call: PauseCall) -> String {
        let seconds = driverCallLimit.components.seconds
        switch call {
        case .pause: return "The VM did not answer the pause within \(seconds) seconds."
        case .resume: return "The VM did not answer the resume within \(seconds) seconds."
        }
    }

    private func fail(_ entry: Entry, _ failure: String, into change: inout VMPauseChange) {
        change.failed[entry.id] = failure
        events(.cleanupFailed(entry.id, failure))
    }

    /// Records that `entry` runs again after a pause.
    private func resumed(_ entry: Entry) async {
        if let since = entry.pausedSince {
            entry.pausedTotal += clock.now() - since
            entry.pausedSince = nil
        }
        await entry.channels.resetHeartbeat()
        events(.resumed(entry.id))
    }

    /// Asks every driver at once and hands each outcome to `apply` on the actor as soon as it
    /// arrives. Returns after `driverCallLimit` at the latest: a call still under way then is
    /// left running in its own task, and `callLanded` handles it when it returns.
    private func callDrivers(
        _ targets: [Entry], _ call: PauseCall, reason: VMPauseReason,
        apply: nonisolated(nonsending) (Entry, CallOutcome) async -> Void
    ) async {
        guard !targets.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        let clock = self.clock
        await withTaskGroup(of: (VMID, CallOutcome).self) { group in
            for entry in targets {
                let id = entry.id
                let driver = entry.driver
                let count = entry.pauseCounts[reason, default: 0]
                let landed: @Sendable (String?) -> Void = { failure in
                    Task {
                        await self.lateCallReturned(
                            id, call, reason: reason, count: count, failure: failure)
                    }
                }
                group.addTask {
                    let outcome = await Self.race(
                        driver, call, clock: clock, limit: Self.driverCallLimit, late: landed)
                    return (id, outcome)
                }
            }
            for await (id, outcome) in group {
                if let entry = byID[id] { await apply(entry, outcome) }
            }
        }
    }

    /// Runs one driver call against its limit on `clock`. The call runs in a task of its own,
    /// so the limit can end the wait without it. When the limit came first, `late` is told
    /// how the call ended once it does (nil when it worked).
    private static func race(
        _ driver: any VMDriver, _ call: PauseCall, clock: any TelemetryClock, limit: Duration,
        late: @escaping @Sendable (String?) -> Void
    ) async -> CallOutcome {
        let race = CallRace<CallOutcome>()
        let timer = Task {
            do {
                try await clock.sleep(for: limit)
            } catch {
                return
            }
            _ = race.finish(.timedOut)
        }
        Task {
            var failure: String?
            do throws(AviaryError) {
                switch call {
                case .pause: try await driver.pause()
                case .resume: try await driver.resume()
                }
            } catch {
                failure = error.message
            }
            let outcome: CallOutcome = failure.map { .failed($0) } ?? .done
            if !race.finish(outcome) { late(failure) }
        }
        let outcome = await race.wait()
        timer.cancel()
        return outcome
    }

    /// Spec is silent on the wording: the `paused` event of a VM left paused because the undo
    /// of a pause that came back late did not work.
    static let lateUndoMessage =
        "The VM stays paused: a pause that came back late could not be undone."

    /// A driver call that passed its limit has returned: `callLanded` brings the VM back to
    /// what its reasons say, the late landing handler is told, and a late resume that failed is
    /// tried again like any failed resume.
    ///
    /// Accepted and left: a driver call
    /// that never returns never gets here. The VM keeps `callOut`, every later pause or resume
    /// of it is refused as busy, and it stays as it is until its run is stopped.
    private func lateCallReturned(
        _ id: VMID, _ call: PauseCall, reason: VMPauseReason, count: Int, failure: String?
    ) async {
        let retry = await callLanded(id, call, reason: reason, count: count, failure: failure)
        noteLateLanding()
        guard retry else { return }
        for _ in 0..<Self.resumeRetries {
            do {
                try await clock.sleep(for: Self.resumeRetryDelay)
            } catch {
                return
            }
            let change = await resumeAll(reason: reason, only: id)
            noteLateLanding()
            guard change.failed[id] != nil else { return }
        }
    }

    /// A driver call returned after its limit. What happens then was chosen here: it
    /// says a pause that lands late is resumed. The VM is brought back to what its reasons say:
    /// - a late pause that worked is undone with a resume, since the VM did not gain the
    ///   reason and is meant to run; when that resume fails, or passes its limit, the VM is
    ///   recorded as paused for `reason`, so a resume sees it;
    /// - a late resume that worked ends the pause for `reason`: the VM is recorded as running
    ///   when it has no other reason, and paused again when it has one. A pause of `reason`
    ///   asked after the resume started (`count` moved), with no ask to resume after it, is
    ///   such a reason: the VM keeps it and is paused again.
    /// - a late resume that failed changed nothing at the driver; it is tried again while the
    ///   VM is still meant to run.
    /// A late pause that failed changed nothing at the driver.
    /// Returns true when the resume of `reason` is to be tried again.
    private func callLanded(
        _ id: VMID, _ call: PauseCall, reason: VMPauseReason, count: Int, failure: String?
    ) async -> Bool {
        await takePauseTurn()
        defer { endPauseTurn() }
        guard let entry = entries[id] else { return false }
        entry.callOut = false
        guard entry.finishTask == nil else { return false }
        if failure != nil {
            return call == .resume && entry.pauseReasons.contains(reason)
                && entry.wantsToRun(reason)
        }
        var change = VMPauseChange()
        switch call {
        case .pause:
            guard !entry.isPaused else { return false }
            var undoFailed = false
            await callDrivers([entry], .resume, reason: reason) { entry, outcome in
                switch outcome {
                case .done:
                    await entry.channels.resetHeartbeat()
                case .failed(let failure):
                    undoFailed = true
                    stayPaused(entry, reason: reason)
                    fail(entry, failure, into: &change)
                case .timedOut:
                    stayPaused(entry, reason: reason)
                    entry.callOut = true
                    fail(entry, Self.lateMessage(.resume), into: &change)
                }
            }
            return undoFailed && entry.wantsToRun(reason)
        case .resume:
            let newerPause =
                entry.pauseCounts[reason, default: 0] != count && !entry.wantsToRun(reason)
            if newerPause {
                entry.pauseReasons.insert(reason)
            } else {
                entry.pauseReasons.remove(reason)
            }
            guard entry.isPaused else {
                // A VM never recorded as paused (the resume undid a late pause) gets no event.
                if entry.pausedSince == nil {
                    await entry.channels.resetHeartbeat()
                } else {
                    await resumed(entry)
                }
                return false
            }
            let other = entry.pauseReasons.sorted { $0.rawValue < $1.rawValue }.first ?? reason
            await callDrivers([entry], .pause, reason: other) { entry, outcome in
                switch outcome {
                case .done:
                    break
                case .failed(let failure):
                    fail(entry, failure, into: &change)
                case .timedOut:
                    entry.callOut = true
                    fail(entry, Self.lateMessage(.pause), into: &change)
                }
            }
            return false
        }
    }

    /// Records `entry` as paused for `reason` after the undo of a late pause did not work.
    private func stayPaused(_ entry: Entry, reason: VMPauseReason) {
        let wasPaused = entry.isPaused
        entry.pauseReasons.insert(reason)
        guard !wasPaused else { return }
        entry.pausedSince = clock.now()
        events(.paused(entry.id, Self.lateUndoMessage))
    }

    private func takePauseTurn() async {
        if !pausing {
            pausing = true
            return
        }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    private func endPauseTurn() {
        pauseGeneration &+= 1
        if pauseWaiters.isEmpty {
            pausing = false
        } else {
            pauseWaiters.removeFirst().resume()
        }
    }

    /// How long VM `id` has been paused so far, for any reason, the pause that still lasts
    /// included, on the manager's clock. Zero for an unknown VM. A build's step clock stops
    /// while its VM is paused (low disk pauses VMs, it does not end them).
    public func pausedTime(_ id: VMID) -> Duration {
        guard let entry = entries[id] else { return .zero }
        var total = entry.pausedTotal
        if let since = entry.pausedSince { total += clock.now() - since }
        return total
    }

    // MARK: Restart and sweeps

    /// At start-up, before any VM starts: a VM lives only as long as the process that
    /// started it, so every VM a dead daemon left is marked stopped and its folder deleted.
    /// Then the folders of kept VMs whose 24 hours are over are deleted. Returns the VMs marked
    /// stopped.
    ///
    /// A VM started with `advanced.keepVM` (its folder holds `keepVMMarkerName`) keeps its
    /// folder, which is deleted 24 hours after the restart, as after any stop.
    ///
    /// A run VM of a run in `keeping` keeps its folder and disk too, for 24 hours, so that a
    /// new VM can take the disk over (`VMStartRequest.takeOver`). The caller sets
    /// `runs.vmDiskKept` for these runs.
    ///
    /// A build VM's disk in the build folder is the build's to clean.
    public func recoverAfterRestart(
        keeping: Set<RunID> = []
    ) async throws(AviaryError) -> [VMID] {
        var recovered: [VMID] = []
        for vm in try await records.vmsLeftRunning() where entries[vm.id] == nil {
            let stoppedAt = wallClock()
            var deleteAfter: EpochMicroseconds?
            if let vmFolder = try? self.vmFolder(vm.id) {
                let kept = vm.kind == .run && vm.runId.map(keeping.contains) == true
                if kept || Self.hasKeepMarker(in: vmFolder) {
                    deleteAfter = stoppedAt + Self.keepVMMicroseconds
                } else {
                    do {
                        try DiskOps.deleteFolder(at: vmFolder, inside: folder.root)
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

    /// Deletes the folders of stopped VMs whose `deleteAfter` has passed. Returns
    /// the VMs whose folder existed and was deleted.
    public func deleteExpiredFolders() async throws(AviaryError) -> [VMID] {
        var deleted: [VMID] = []
        for vm in try await records.vmsDue(forDeletionAt: wallClock()) {
            guard let vmFolder = try? self.vmFolder(vm.id),
                FileManager.default.fileExists(atPath: vmFolder.path)
            else { continue }
            do {
                try DiskOps.deleteFolder(at: vmFolder, inside: folder.root)
                deleted.append(vm.id)
            } catch {
                events(.cleanupFailed(vm.id, error.message))
            }
        }
        return deleted
    }

    // MARK: Kept disks

    /// True when the folder of a VM that does not run here holds a disk file.
    public func hasStoppedDisk(_ id: VMID) -> Bool {
        guard entries[id] == nil, let source = try? vmFolder(id) else { return false }
        var info = stat()
        return lstat(source.appendingPathComponent(Self.diskFileName).path, &info) == 0
            && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The disk of `kept`, when the new VM of `request` may take it. Every refusal has its
    /// own message. The guest's file system is never read.
    private func keptDisk(
        _ kept: KeptDisk, for request: VMStartRequest
    ) async throws(AviaryError) -> (disk: URL, guestProtocol: Int) {
        let name = kept.vm.rawValue
        func refused(_ why: String) -> AviaryError {
            AviaryError(.invalidState, message: "Aviary cannot use the disk of \(name): \(why)")
        }
        let row = try await records.vm(id: kept.vm)
        let marked = try await records.runKeepsDisk(kept.run)
        guard let row else { throw refused("there is no such VM.") }
        guard row.state == .stopped, entries[kept.vm] == nil else {
            throw refused("the VM is not stopped.")
        }
        guard row.kind == .run, row.runId == kept.run else {
            throw refused("it belongs to another run.")
        }
        guard marked else { throw refused("the run was not marked as keeping it.") }
        guard row.imageId == request.imageId else { throw refused("its image is another one.") }
        let source = try vmFolder(kept.vm)
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            throw refused("there is no disk file.")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw refused("its folder is not a plain folder.")
        }
        let disk = source.appendingPathComponent(Self.diskFileName, isDirectory: false)
        guard lstat(disk.path, &info) == 0 else { throw refused("there is no disk file.") }
        // Checked before the disk is moved: the note is the hello of the guest on this disk.
        guard let guestProtocol = Self.guestProtocol(in: source),
            guestProtocol <= GuestProtocol.current
        else { throw refused("its guest protocol is not one this Aviary speaks.") }
        guard guestProtocol >= GuestProtocol.firstKeptDiskProtocol else {
            throw refused("its guest protocol is too old to boot this disk again.")
        }
        return (disk, guestProtocol)
    }

    private static func writeGuestProtocol(
        _ number: Int, in folder: URL
    ) throws(AviaryError) {
        do {
            try Data("\(number)".utf8).write(
                to: folder.appendingPathComponent(guestProtocolFileName), options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "Aviary could not note the guest protocol.")
        }
    }

    private static func guestProtocol(in folder: URL) -> Int? {
        let url = folder.appendingPathComponent(guestProtocolFileName)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size <= 16, let data = try? Data(contentsOf: url)
        else { return nil }
        return Int(String(decoding: data, as: UTF8.self))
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

    /// Creates a folder with mode 0700. Only `aviaryd` writes the data folder.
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

/// The first of a driver call and its limit to finish wins; the other is told it lost.
private final class CallRace<Outcome: Sendable>: Sendable {
    private struct State {
        var outcome: Outcome?
        var waiter: CheckedContinuation<Outcome, Never>?
    }

    private let state = Mutex(State())

    /// Sets the outcome. Returns false when another outcome came first.
    func finish(_ outcome: Outcome) -> Bool {
        let (won, waiter) = state.withLock {
            state -> (Bool, CheckedContinuation<Outcome, Never>?) in
            guard state.outcome == nil else { return (false, nil) }
            state.outcome = outcome
            defer { state.waiter = nil }
            return (true, state.waiter)
        }
        waiter?.resume(returning: outcome)
        return won
    }

    /// Waits for the first outcome.
    func wait() async -> Outcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            let ready = state.withLock { state -> Outcome? in
                if let outcome = state.outcome { return outcome }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
