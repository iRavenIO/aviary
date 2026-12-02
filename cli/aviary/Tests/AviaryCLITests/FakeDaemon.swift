import AviaryKit
import Darwin
import Foundation
import Synchronization

@testable import aviary

/// An in-process daemon behind an anonymous listener. It answers what the run commands call.
final class FakeDaemon: NSObject, AviaryDaemonProtocol, @unchecked Sendable {
    struct State {
        var banner = "Aviary \u{25B8} Claude Code · test banner"
        var warnings: [String] = []
        var progress: [String] = []
        var startError: AviaryError?
        var stopError: AviaryError?
        var runs: [RunSummary] = []
        var requests: [StartRunRequest] = []
        var stopped: [String] = []
        /// The runs `attachRun` was asked for, and the error it answers with.
        var attached: [String] = []
        var attachError: AviaryError?
        var noTerminal = false
        /// The state `getRun` reports. Nil: `getRun` fails, as for a daemon that cannot say.
        var finalState: RunState?
        /// `hello` and `getRun` that never answer.
        var silentHello = false
        var silentGetRun = false
        /// What `getRun` says about the output folder, and what `startRun` says about the filter.
        var outputFolder: String?
        var terminalFilter: Bool?
        var getRunCalls = 0
        /// What the daemon's end of the terminal does. It gets the descriptor and closes it.
        var script: @Sendable (Int32) -> Void = { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
    }

    let state = Mutex(State())
    private let listener: DaemonListener

    override init() {
        // The exporter needs `self`; a box breaks the cycle.
        let box = Box()
        listener = try! DaemonListener(
            target: .anonymous, policy: .debug(), exporter: { box.daemon! })
        super.init()
        box.daemon = self
        listener.resume()
    }

    final class Box: @unchecked Sendable { var daemon: FakeDaemon? }

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    func connection() -> DaemonConnection {
        DaemonConnection(endpoint: endpoint, policy: .debug())
    }

    func shutDown() { listener.invalidate() }

    // MARK: The protocol

    func hello(clientVersion: Int, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        if state.withLock({ $0.silentHello }) { return }
        let info = DaemonInfo(protocolVersion: ProtocolVersion.current, daemonVersion: "test")
        reply(try! XPCEnvelope.encode(info), nil)
    }

    func effectiveConfig(
        projectId: String, agentId: String, overrides: Data,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func readConfigFile(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func validateConfig(
        path: String, text: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func saveConfigFile(
        path: String, text: String, baseHash: String,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func startRun(
        request: Data, progress: RunProgressSink,
        reply: @escaping @Sendable (Data?, FileHandle?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(StartRunRequest.self, from: request)
        let snapshot = state.withLock { state -> State in
            state.requests.append(decoded)
            return state
        }
        for text in snapshot.progress {
            progress.runProgress(try! XPCEnvelope.encode(RunProgress(text: text)))
        }
        if let error = snapshot.startError {
            reply(nil, nil, try! XPCEnvelope.encode(error))
            return
        }
        let started = StartRunReply(
            runId: "run_01", banner: snapshot.banner, warnings: snapshot.warnings,
            terminalFilter: snapshot.terminalFilter)
        if snapshot.noTerminal {
            reply(try! XPCEnvelope.encode(started), nil, nil)
            return
        }
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let daemonEnd = fds[1]
        let script = snapshot.script
        DispatchQueue.global().async { script(daemonEnd) }
        reply(
            try! XPCEnvelope.encode(started),
            FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func attachRun(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let snapshot = state.withLock { state -> State in
            state.attached.append(runId)
            return state
        }
        if let error = snapshot.attachError {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let daemonEnd = fds[1]
        let script = snapshot.script
        DispatchQueue.global().async { script(daemonEnd) }
        reply(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func stopRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let error = state.withLock { state -> AviaryError? in
            state.stopped.append(runId)
            return state.stopError
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        let run = RunSummary(
            id: runId, projectId: "p", agentId: "claude-code", state: .interrupted, cwd: "/x",
            profile: "default")
        reply(try! XPCEnvelope.encode(run), nil)
    }

    func listRuns(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(state.withLock { $0.runs }), nil)
    }

    func getRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (known, silent, folder) = state.withLock { state -> (RunState?, Bool, String?) in
            state.getRunCalls += 1
            return (state.finalState, state.silentGetRun, state.outputFolder)
        }
        if silent { return }
        guard let known else {
            reply(nil, unsupported())
            return
        }
        let run = RunSummary(
            id: runId, projectId: "p", agentId: "claude-code", state: known, cwd: "/x",
            profile: "default", outputFolder: folder)
        reply(try! XPCEnvelope.encode(run), nil)
    }

    func listImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode([ImageSummary]()), nil)
    }

    private func unsupported() -> Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }
}
