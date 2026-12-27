import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization

// A run with nobody there: what its request may hold, and the bounded copy of what
// its program writes.

public enum HeadlessRun {
    /// Whether nobody can answer the run's access requests, as its row says.
    public static func hasNobody(_ run: Run) -> Bool { RunStartFacts.hasNobody(run) }

    /// The note of a task that asks for permission with an agent that then runs its commands
    /// anyway, or nil when asking protects something. Such a task is refused when the policy
    /// `barred` Allow all: the policy's limit would hold nothing.
    static func askNote(
        _ launch: RunAgentLaunch, _ config: FrozenRunConfig, barred: Bool
    ) throws(AviaryError) -> String? {
        guard !config.skipPermissions, launch.headless?.refusesWithoutAnswer == false else {
            return nil
        }
        let name = launch.displayName
        if barred {
            throw AviaryError(
                .configInvalid,
                message: "The policy does not allow Allow all, and \(name) cannot keep to that in "
                    + "a task: with nobody there to ask, it runs its commands without asking. Run "
                    + "it in a terminal without --task, or use another agent.")
        }
        return "This run asks for permission, but \(name) cannot ask in a task: with nobody there, "
            + "it runs its commands without asking."
    }

    /// What the run's row says: who can answer it and how long it lives.
    public static func interaction(_ run: Run) -> RunInteraction {
        hasNobody(run) ? .nobody : .terminal
    }
    public static func life(_ run: Run) -> RunLife { RunStartFacts.isTask(run) ? .task : .session }

    /// An unknown word was refused by the decode already.
    static func check(_ request: StartRunRequest) throws(AviaryError) {
        func refuse(_ why: String) -> AviaryError { AviaryError(.configInvalid, message: why) }
        if request.interaction == .nobody {
            guard request.life == .task else {
                throw refuse(
                    "A run with interaction none and life session is not offered on this Mac.")
            }
            guard request.prompt != nil else {
                throw refuse("A run with interaction none needs a prompt.")
            }
            // A detached start has no client terminal, whatever its streams say.
            let streams = [request.stdin, request.stdout, request.stderr]
            guard request.detached == true || !streams.contains(.tty) else {
                throw refuse("A run with interaction none has no terminal.")
            }
        }
        // A task with a terminal that asks to be kept is
        // refused too, since the run could not do what was asked.
        if request.life == .task, request.keepRunning == true || request.restart != nil {
            throw refuse("A task ends with its program, so it takes no keepRunning and no restart.")
        }
    }

    /// No client terminal, a fixed size, and pipes for the three streams.
    static func usePipes(_ request: inout StartRunRequest) {
        request.detached = true
        request.columns = RunCoordinator.detachedColumns
        request.rows = RunCoordinator.detachedRows
        request.stdin = .pipe
        request.stdout = .pipe
        request.stderr = .pipe
    }
}

/// The newest bytes of a stream, at most `limit`, and how many were dropped.
/// The newest are kept: a program's result comes last, so the oldest bytes go.
struct NewestBytes: Sendable {
    let limit: Int
    private var bytes: [UInt8] = []
    /// Where the oldest byte is, once `bytes` is full.
    private var start = 0
    private(set) var dropped: Int64 = 0

    init(limit: Int) { self.limit = limit }

    mutating func append(_ more: [UInt8]) {
        var rest = more[...]
        if rest.count > limit {
            dropped += Int64(rest.count - limit)
            rest = rest.suffix(limit)
        }
        let room = min(limit - bytes.count, rest.count)
        bytes.append(contentsOf: rest.prefix(room))
        rest = rest.dropFirst(room)
        dropped += Int64(rest.count)
        while !rest.isEmpty {
            let part = rest.prefix(limit - start)
            bytes.replaceSubrange(start..<(start + part.count), with: part)
            start = (start + part.count) % limit
            rest = rest.dropFirst(part.count)
        }
    }

    var data: Data { Data(bytes[start...]) + Data(bytes[..<start]) }
}

/// What a headless program wrote, bounded whatever it writes.
final class HeadlessOutput: Sendable {
    static let outputLimit = 4 << 20
    static let errorLimit = 256 << 10

    private struct State {
        var output = NewestBytes(limit: HeadlessOutput.outputLimit)
        var error = NewestBytes(limit: HeadlessOutput.errorLimit)
    }
    private let state = Mutex(State())

    func take(_ frame: TerminalFrame) {
        switch frame {
        case .data(let bytes): state.withLock { $0.output.append(bytes) }
        case .stderr(let bytes): state.withLock { $0.error.append(bytes) }
        default: break
        }
    }

    func taken() -> (output: Data, error: Data, droppedOutput: Int64, droppedError: Int64) {
        state.withLock { ($0.output.data, $0.error.data, $0.output.dropped, $0.error.dropped) }
    }
}

/// The way from a terminal to a program with nobody at it: every frame of every terminal is dropped,
/// signals too, whatever the client sends. The daemon's own Stop does not come this way.
struct NoInputLink: TerminalGuestLink {
    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {}
}

/// The run's relay with the collector in front. The daemon never types into such a run: its
/// program's input has ended, so `typeCommand` keeps the refusal of `RunRelay`.
final class HeadlessRelay: RunRelay, RunRelayRecording {
    private let relay: any RunRelay
    private let output: HeadlessOutput

    init(_ relay: any RunRelay, output: HeadlessOutput) {
        self.relay = relay
        self.output = output
    }

    func receive(_ frame: TerminalFrame) {
        // Before the relay, so all output is here when it reports the exit.
        output.take(frame)
        relay.receive(frame)
    }
    func terminalRefused(_ reason: String) { relay.terminalRefused(reason) }
    func start() { relay.start() }
    func close() { relay.close() }
    func fail(_ reason: String) { relay.fail(reason) }
    func attach() throws(AviaryError) -> FileHandle { try relay.attach() }
    var terminalCount: Int { relay.terminalCount }
    func recordingClosed() async {
        await (relay as? any RunRelayRecording)?.recordingClosed()
    }
}
