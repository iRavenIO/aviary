import AviaryKit
import Darwin
import Foundation
import Synchronization

// Shell terminals in a run's VM (rulings J1, J2, amendment C35).
//
// Each shell is one guest connection on vsock port 1019 and one socket pair to the client. Two
// pumps relay between them, one frame at a time each way, so neither side can grow the daemon's
// memory:
//
// - From the guest, the daemon parses every frame (`TerminalFrame.decode`, direction from the
//   guest), encodes the checked value again and writes it to the client before it reads the
//   guest again. A client that reads slowly holds the guest back; the shell is closed only when
//   the client has taken nothing for `stallLimit` (review finding M1). A frame that is too long,
//   of an unknown type, of the wrong direction or out of range, and any frame after the exit
//   frame, closes that shell alone. So the client's `TerminalLink` only ever parses frames the
//   daemon wrote. Frames read before the guest's end of stream, a refusal sentence or the exit
//   frame, reach the client before its socket closes (findings L1, L2).
// - From the client, frames are read, checked and written to the guest one at a time. A guest
//   that does not read holds the client back. A watch on the client's socket sees its close at
//   once, also while a write to the guest waits (finding M3).
//
// Nothing of a shell is recorded: no `terminal.cast`, no event, no trace. The relay has no tap,
// no record handler and no log of what passes.
//
// The shell ends once, on the first of: the client closes its socket, the guest closes its
// connection, a refused frame, a stalled client, a write that fails, or `close()`. Its end
// closes both the client's socket and the guest connection and calls `closed` once.

/// The relay of one shell terminal.
public final class ShellRelay: Sendable {
    /// Spec is silent: how long a client may take nothing while output waits for it before the
    /// shell is closed (owner's ruling on review finding M1: 30 seconds).
    public static let stallLimit = Duration.seconds(30)
    /// The most bytes one read takes from either side.
    static let readChunk = 64 * 1024
    /// Spec is silent: writes to the client go in pieces of this size; each piece taken counts as
    /// progress for `stallLimit`.
    static let writeChunk = 4 * 1024

    private struct State {
        var ended = false
        var tasks: [Task<Void, Never>] = []
        /// When the write to the client that waits now began; nil when none waits.
        var pendingSince: Duration?
    }

    private let guest: any GuestConnection
    private let client: FileDescriptorConnection
    private let clock: any TelemetryClock
    private let stallLimit: Duration
    private let beforeInput: @Sendable () async throws(AviaryError) -> Void
    private let closed: @Sendable () -> Void
    private let state = Mutex(State())

    private init(
        guest: any GuestConnection, client: FileDescriptorConnection, clock: any TelemetryClock,
        stallLimit: Duration, beforeInput: @escaping @Sendable () async throws(AviaryError) -> Void,
        closed: @escaping @Sendable () -> Void
    ) {
        self.guest = guest
        self.client = client
        self.clock = clock
        self.stallLimit = stallLimit
        self.beforeInput = beforeInput
        self.closed = closed
    }

    /// Starts a shell over `guest`, a connection on port 1019 whose first frame (the resize) was
    /// sent, and returns the relay and the client's end of its socket pair. The relay owns
    /// `guest` and closes it; when no socket can be made, `guest` is closed and `closed` called
    /// before the error is thrown.
    ///
    /// - Parameters:
    ///   - stallLimit: how long the client may take nothing while output waits for it.
    ///   - clock: the clock of `stallLimit`; tests pass a manual one.
    ///   - beforeInput: asked before each frame from the client goes to the guest; it wakes a
    ///     run on standby. When it throws, the shell is closed.
    ///   - closed: called once when the shell has ended.
    public static func open(
        guest: any GuestConnection,
        stallLimit: Duration = ShellRelay.stallLimit,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        beforeInput: @escaping @Sendable () async throws(AviaryError) -> Void = {},
        closed: @escaping @Sendable () -> Void = {}
    ) throws(AviaryError) -> (relay: ShellRelay, client: FileHandle) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            let reason = String(cString: strerror(errno))
            guest.close()
            closed()
            throw AviaryError(.internal, message: "No shell socket could be made: \(reason)")
        }
        for descriptor in pair { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        // The watch is set up while pair[0] is surely open, before anything can close it.
        let watch = kqueue()
        var change = kevent(
            ident: UInt(pair[0]), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR),
            fflags: 0, data: 0, udata: nil)
        guard watch >= 0, kevent(watch, &change, 1, nil, 0, nil) == 0 else {
            let reason = String(cString: strerror(errno))
            if watch >= 0 { Darwin.close(watch) }
            for descriptor in pair { Darwin.close(descriptor) }
            guest.close()
            closed()
            throw AviaryError(.internal, message: "No shell socket could be watched: \(reason)")
        }
        let shell = ShellRelay(
            guest: guest, client: FileDescriptorConnection(adopting: pair[0]), clock: clock,
            stallLimit: stallLimit, beforeInput: beforeInput, closed: closed)
        shell.start(watch: watch)
        // The client's handle is the only reference to pair[1], so the watch sees its close.
        return (shell, FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
    }

    /// Ends the shell: closes the client's socket and the guest connection.
    public func close() {
        finish()
    }

    /// True once the shell has ended.
    public var hasEnded: Bool { state.withLock { $0.ended } }

    private func start(watch: Int32) {
        let tasks = [
            Task { await self.pumpFromGuest() },
            Task { await self.pumpFromClient() },
            Task { await self.watchStall() },
        ]
        let late = state.withLock { state -> Bool in
            if state.ended { return true }
            state.tasks = tasks
            return false
        }
        if late { for task in tasks { task.cancel() } }
        Thread.detachNewThread { [weak self] in
            Self.watchClose(watch) { [weak self] in self }
        }
    }

    private func finish() {
        let tasks = state.withLock { state -> [Task<Void, Never>]? in
            guard !state.ended else { return nil }
            state.ended = true
            defer { state.tasks = [] }
            return state.tasks
        }
        guard let tasks else { return }
        client.close()
        guest.close()
        for task in tasks { task.cancel() }
        closed()
    }

    // MARK: The client's close

    /// Waits on `watch` for the end of the client's stream. The kernel marks it as soon as the
    /// client closes, with frames still unread, so a pump that waits on the guest does not hide
    /// it. Owns `watch` and closes it.
    private static func watchClose(_ watch: Int32, _ relay: () -> ShellRelay?) {
        defer { Darwin.close(watch) }
        var event = kevent()
        var timeout = timespec(tv_sec: 0, tv_nsec: 200_000_000)
        while true {
            guard let ended = relay()?.hasEnded, !ended else { return }
            let count = kevent(watch, nil, 0, &event, 1, &timeout)
            if count < 0, errno != EINTR { return }
            if count > 0, event.flags & UInt16(EV_EOF) != 0 {
                relay()?.finish()
                return
            }
        }
    }

    // MARK: From the guest

    private func pumpFromGuest() async {
        var decoder = TerminalFrame.makeDecoder()
        var exitSeen = false
        while !exitSeen {
            let chunk: [UInt8]
            do {
                chunk = try await guest.read(maxLength: Self.readChunk)
            } catch {
                break
            }
            if chunk.isEmpty || Task.isCancelled { break }
            var input = chunk[...]
            do throws(AviaryError) {
                while let raw = try decoder.next(from: &input) {
                    // The exit frame is the last one.
                    guard !exitSeen else {
                        throw AviaryError(.invalidState, message: "a frame after the exit frame")
                    }
                    let frame = try TerminalFrame.decode(frame: raw, direction: .fromGuest)
                    try await sendClient(frame.frame(direction: .fromGuest).encoded())
                    if case .exit = frame { exitSeen = true }
                }
            } catch {
                // Over-long, unknown, out of range or in the wrong direction: this shell ends.
                break
            }
        }
        // Everything read was written to the client first: it reads it before the end.
        finish()
    }

    /// Writes to the client in pieces; each piece taken is progress for `stallLimit`.
    private func sendClient(_ bytes: [UInt8]) async throws(AviaryError) {
        var index = 0
        while index < bytes.count {
            let end = min(index + Self.writeChunk, bytes.count)
            let now = clock.now()
            state.withLock { $0.pendingSince = now }
            defer { state.withLock { $0.pendingSince = nil } }
            try await client.write(Array(bytes[index..<end]))
            index = end
        }
    }

    /// Closes the shell once a write to the client has waited `stallLimit`.
    private func watchStall() async {
        while !Task.isCancelled {
            let since = state.withLock { $0.pendingSince }
            var wait = stallLimit
            if let since {
                let waited = clock.now() - since
                if waited >= stallLimit {
                    finish()
                    return
                }
                wait = stallLimit - waited
            }
            do {
                try await clock.sleep(for: wait)
            } catch {
                return
            }
        }
    }

    // MARK: From the client

    private func pumpFromClient() async {
        var decoder = TerminalFrame.makeDecoder()
        reading: while true {
            let chunk: [UInt8]
            do {
                chunk = try await client.read(maxLength: Self.readChunk)
            } catch {
                break
            }
            if chunk.isEmpty || Task.isCancelled { break }
            var input = chunk[...]
            do throws(AviaryError) {
                while let raw = try decoder.next(from: &input) {
                    var frame = try TerminalFrame.decode(frame: raw, direction: .toGuest)
                    if case .resize(let rows, let columns) = frame {
                        // Ruling J2 bounds the size at 1 to 1000; a later resize past it is
                        // clamped, so a large window keeps its shell.
                        frame = .resize(rows: Self.clamp(rows), columns: Self.clamp(columns))
                    }
                    let bytes = try frame.frame(direction: .toGuest).encoded()
                    try await beforeInput()
                    try await guest.write(bytes)
                }
            } catch {
                break reading
            }
        }
        finish()
    }

    static func clamp(_ value: Int) -> Int {
        min(max(value, ShellLimits.dimension.lowerBound), ShellLimits.dimension.upperBound)
    }
}

// MARK: Slots

/// Up to `limit` open shells (rulings J1, J2). A slot is taken before a shell is opened, so
/// opens that run at the same time never pass the limit, and is given back when the shell ends.
/// After `closeAll()` no slot is given and every item is closed.
public final class ShellSlots<Item: Sendable>: Sendable {
    /// One taken slot.
    public struct Slot: Sendable, Hashable {
        let id: Int
    }

    private struct State {
        var taken: Set<Int> = []
        var items: [Int: Item] = [:]
        var next = 0
        var closed = false
    }

    private let limit: Int
    private let closeItem: @Sendable (Item) -> Void
    private let changed: @Sendable (_ taken: Bool) -> Void
    private let state = Mutex(State())

    /// - Parameters:
    ///   - closeItem: closes one item; called outside the lock.
    ///   - changed: true when a slot is taken, false when it is given back; once each.
    public init(
        limit: Int = ShellLimits.perRun,
        closeItem: @escaping @Sendable (Item) -> Void,
        changed: @escaping @Sendable (_ taken: Bool) -> Void = { _ in }
    ) {
        self.limit = max(limit, 0)
        self.closeItem = closeItem
        self.changed = changed
    }

    /// The slots taken now, shells being opened included.
    public var count: Int { state.withLock { $0.taken.count } }

    /// Takes a slot. Throws `capacity` at the limit and `invalidState` after `closeAll()`.
    public func take() throws(AviaryError) -> Slot {
        let limit = limit
        let outcome = state.withLock { state -> Result<Int, AviaryError> in
            guard !state.closed else { return .failure(Self.closedError) }
            guard state.taken.count < limit else {
                return .failure(
                    AviaryError(
                        .capacity,
                        message: "The run has \(limit) shell terminals open already, the most "
                            + "it may have. Close one first."))
            }
            let id = state.next
            state.next += 1
            state.taken.insert(id)
            return .success(id)
        }
        let id = try outcome.get()
        changed(true)
        return Slot(id: id)
    }

    /// Puts `item` in its slot. False when the slot was given back or `closeAll()` came first:
    /// the caller closes the item then.
    public func fill(_ slot: Slot, with item: Item) -> Bool {
        state.withLock { state in
            guard !state.closed, state.taken.contains(slot.id) else { return false }
            state.items[slot.id] = item
            return true
        }
    }

    /// Gives a slot back. Its item is not closed here. A second call does nothing.
    public func giveBack(_ slot: Slot) {
        let removed = state.withLock { state -> Bool in
            state.items[slot.id] = nil
            return state.taken.remove(slot.id) != nil
        }
        if removed { changed(false) }
    }

    /// Closes every item, gives every slot back and takes no more.
    public func closeAll() {
        let (items, slots) = state.withLock { state -> ([Item], Int) in
            state.closed = true
            let items = Array(state.items.values)
            let slots = state.taken.count
            state.items = [:]
            state.taken = []
            return (items, slots)
        }
        for item in items { closeItem(item) }
        for _ in 0..<slots { changed(false) }
    }

    static var closedError: AviaryError {
        AviaryError(.invalidState, message: "The run's shell terminals are closed.")
    }
}

// MARK: Guest connections

/// The guest connections of the shells of one VM. `GuestChannels.close()` closes them all.
final class GuestShellConnections: Sendable {
    let slots = ShellSlots<any GuestConnection>(closeItem: { $0.close() })

    /// Takes a slot for one more connection.
    func take() throws(AviaryError) -> ShellSlots<any GuestConnection>.Slot {
        try slots.take()
    }

    /// Keeps `connection` in `slot` and returns the form whose `close()` gives the slot back.
    /// Nil, with the connection closed and the slot given back, after `closeAll()`.
    func admit(
        _ slot: ShellSlots<any GuestConnection>.Slot, _ connection: any GuestConnection
    ) -> (any GuestConnection)? {
        let tracked = TrackedShellConnection.wrap(connection) { [slots] in slots.giveBack(slot) }
        guard slots.fill(slot, with: tracked) else {
            tracked.close()
            return nil
        }
        return tracked
    }

    func closeAll() { slots.closeAll() }

    var count: Int { slots.count }
}

/// A guest connection that gives its slot back when it closes.
class TrackedShellConnection: GuestConnection, @unchecked Sendable {
    fileprivate let inner: any GuestConnection
    private let onClose: @Sendable () -> Void
    private let closed = Mutex(false)

    /// The wrapper that fits `inner`: it half-closes only when `inner` can, so a test for
    /// half-close support is not answered yes by a wrapper that does nothing.
    static func wrap(
        _ inner: any GuestConnection, onClose: @escaping @Sendable () -> Void
    ) -> TrackedShellConnection {
        inner is any HalfClosableConnection
            ? TrackedShellHalfConnection(inner, onClose: onClose)
            : TrackedShellConnection(inner, onClose: onClose)
    }

    fileprivate init(_ inner: any GuestConnection, onClose: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onClose = onClose
    }

    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        try await inner.read(maxLength: maxLength)
    }

    func write(_ bytes: [UInt8]) async throws(AviaryError) {
        try await inner.write(bytes)
    }

    func close() {
        let first = closed.withLock { isClosed -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        inner.close()
        if first { onClose() }
    }
}

// MARK: Opening

/// Opens shell connections in a run's VM. `GuestChannels` conforms; a test passes a fake.
public protocol ShellOpening: Sendable {
    /// Connects to port 1019 and sends the first frame, the resize. Throws for a build VM, a
    /// guest older than protocol 3 (`GuestProtocol.noShellsMessage`), at the limit of shells,
    /// for a size outside `ShellLimits.dimension`, and when the connection fails.
    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection
}

extension GuestChannels: ShellOpening {}

/// The wrapper over a connection that can half-close: it passes `closeWrite` on.
final class TrackedShellHalfConnection: TrackedShellConnection, HalfClosableConnection,
    @unchecked Sendable
{
    func closeWrite() async {
        if let half = inner as? any HalfClosableConnection { await half.closeWrite() }
    }
}
