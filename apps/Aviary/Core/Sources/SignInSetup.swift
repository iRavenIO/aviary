import AviaryKit
import Darwin
import Foundation
import Observation

// The app runs the setup command of a sign-in way on the Mac, reads the
// token from its output and stores it like a pasted secret. Nothing here logs or writes the
// output. The token lives in bytes, in memory only, and is overwritten after use.

// MARK: Which client lists the ways

/// The one call that lists the sign-in ways of an agent. `LiveDaemonClient` answers it; the
/// credential models find it by casting the credential client they were given.
public protocol SignInWaysClient: Sendable {
    func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply
}

extension LiveDaemonClient: SignInWaysClient {}

/// Where a token found in the output is stored. `CredentialsModel` is the one implementation.
@MainActor
public protocol SignInTokenSink: AnyObject {
    /// Stores the token under the way's slot, header, format and hosts. Overwrites `token` before
    /// it returns. Returns nil on success, otherwise one sentence that holds no secret.
    func storeToken(_ token: inout Data, for way: SignInWay) async -> String?
}

// MARK: The model of one setup run

/// Waits for a duration and throws when the waiting task is cancelled. The app sleeps on the
/// clock; tests resume the wait by hand, so no test waits on the wall clock.
public typealias SignInSleeper = @Sendable (Duration) async throws -> Void

/// What the setup run of one way is doing. It never holds the token or any part of it.
/// `idle -> running -> storing -> stored | failed`, `running -> ended | endedWithoutStoring |
/// failed`. `cancel()` leads back to `idle`, except during `storing`: the call that began runs to
/// its end and sets `stored` or `failed`.
public enum SignInSetupState: Equatable, Sendable {
    case idle
    case running
    /// A token is being stored (no Store button).
    case storing
    case stored
    /// The command ended without a token.
    case ended(exitCode: Int32)
    /// The command printed a token but ended with a status other than 0, so nothing was stored.
    case endedWithoutStoring(exitCode: Int32)
    /// One sentence for the person.
    case failed(String)
}

/// The found token on its way to the store call. One reference only, so a wipe reaches the
/// bytes and not a copy of them.
private final class SignInTokenBox {
    var data: Data
    init(_ data: Data) { self.data = data }
}

/// Runs the setup command of one way and stores the token it prints. The view draws what `onOutput` hands it and sends typed bytes with `send`. A token is
/// stored without a button, once per run, and only when the command exits with status 0 or when
/// no output came for `quietTime` after a token: then the longest token of the run is taken, so a
/// cut redraw or an example printed first does not win. The command is ended after the call.
@MainActor @Observable
public final class SignInSetupModel: CustomStringConvertible, CustomDebugStringConvertible {
    public private(set) var state: SignInSetupState = .idle
    public private(set) var way: SignInWay?
    /// Receives each chunk of output, to draw it. Set by the view.
    @ObservationIgnored public var onOutput: (@MainActor (Data) -> Void)?

    @ObservationIgnored private let host: any SignInHostCommand
    @ObservationIgnored private weak var sink: (any SignInTokenSink)?
    @ObservationIgnored private let sleep: SignInSleeper
    @ObservationIgnored private var reader: SignInTokenReader?
    @ObservationIgnored private var process: (any SignInHostProcess)?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var quiet: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var pending: SignInTokenBox?
    @ObservationIgnored private var storeTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// The length of every buffer this model wiped, in order. Holds no secret; read by tests.
    @ObservationIgnored private(set) var wipedLengthsForTests: [Int] = []
    /// The narrowest terminal the command gets: a token must fit on one line (see the reader).
    public static let minimumColumns = TokenCapture.minimumColumns
    /// No output for this long after a token: the token is taken while the command still runs.
    public static let quietTime: Duration = .milliseconds(1500)
    /// The store call fails after this long without an answer.
    public static let storeTimeout: Duration = .seconds(30)
    public static let timeoutSentence = "The service did not answer. Try again."

    /// - Parameter sleep: waits for the quiet time and the store limit; the clock by default.
    public init(
        host: any SignInHostCommand, sink: any SignInTokenSink,
        sleep: @escaping SignInSleeper = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.sink = sink
        self.sleep = sleep
    }

    public nonisolated var description: String { "SignInSetupModel" }
    public nonisolated var debugDescription: String { "SignInSetupModel" }

    /// Whether the way has a command to run.
    public static func canRun(_ way: SignInWay) -> Bool {
        if case .hostCommand = way.setup { return true }
        return false
    }

    /// Starts the command of `way`. A run that is going is ended first; the result of a store
    /// call that is still open is then dropped.
    public func start(way: SignInWay, columns: Int = 200, rows: Int = 24) {
        guard case .hostCommand(let argv, let tokenPrefix) = way.setup else {
            state = .failed("This way has no command to run. Paste the secret instead.")
            return
        }
        // Checked again here, so that no reply of a daemon makes the app run anything else.
        guard SignInAllowed.allowedHostCommands.contains(argv) else {
            state = .failed("This way names a command Aviary does not run.")
            return
        }
        cancel()
        generation += 1
        let mine = generation
        self.way = way
        let reader = SignInTokenReader(tokenPrefix: tokenPrefix)
        let process: any SignInHostProcess
        do {
            process = try host.start(
                argv: argv, columns: max(columns, Self.minimumColumns), rows: rows)
        } catch {
            state = .failed(CredentialsModel.sentence(error, redacting: nil))
            return
        }
        self.reader = reader
        self.process = process
        state = .running
        pump = Task { [weak self] in
            for await chunk in process.output {
                guard let self, self.generation == mine else { return }
                self.onOutput?(chunk)
                reader.feed(chunk)
                self.armQuietTimer(run: mine)
            }
            // The run in progress at the end of the output counts too.
            reader.finish()
            let code = await process.waitForExit()
            guard let self, self.generation == mine else { return }
            self.commandEnded(code)
        }
    }

    /// Types bytes into the command's terminal.
    public func send(_ bytes: Data) { process?.send(bytes) }

    /// Never narrower than `minimumColumns`, whatever the view asks.
    public func resize(columns: Int, rows: Int) {
        process?.resize(columns: max(columns, Self.minimumColumns), rows: rows)
    }

    /// Any output starts the quiet time again; it runs only while a token is kept.
    private func armQuietTimer(run mine: Int) {
        quiet?.cancel()
        quiet = nil
        guard reader?.hasToken == true else { return }
        let sleep = self.sleep
        quiet = Task { [weak self] in
            do { try await sleep(Self.quietTime) } catch { return }
            guard !Task.isCancelled, let self, self.generation == mine else { return }
            self.takeToken()
        }
    }

    /// Status 0 with a token stores it. Any other status stores nothing and wipes the reader.
    private func commandEnded(_ code: Int32) {
        quiet?.cancel()
        quiet = nil
        guard case .running = state else { return }
        let hadToken = reader?.hasToken == true
        if code == 0 && hadToken {
            takeToken()
            return
        }
        reader?.clear()
        process = nil
        state = hadToken ? .endedWithoutStoring(exitCode: code) : .ended(exitCode: code)
    }

    /// Takes the longest token of this run out of the reader and starts the store call.
    private func takeToken() {
        guard case .running = state, let reader, var token = reader.token else { return }
        reader.clear()
        found(&token)
    }

    /// Starts the one store call of a run. The output stops being read and the reader is cleared
    /// first, so no new copy of the token arrives; once the state left `running`, nothing more is
    /// taken. `token` is the caller's only copy; it is moved into a box or wiped, never left
    /// behind.
    private func found(_ token: inout Data) {
        guard case .running = state else {
            wipe(&token)
            return
        }
        guard let way, let sink else {
            wipe(&token)
            endCommand()
            state = .failed("The sign-in could not be stored. Try again.")
            return
        }
        generation += 1
        let mine = generation
        pump?.cancel()
        pump = nil
        quiet?.cancel()
        quiet = nil
        reader?.clear()
        let box = SignInTokenBox(token)
        token = Data()
        pending = box
        state = .storing
        let sleep = self.sleep
        timeout = Task { [weak self] in
            do { try await sleep(Self.storeTimeout) } catch { return }
            guard !Task.isCancelled, let self, self.generation == mine,
                case .storing = self.state
            else { return }
            // A late answer is ignored for the state; the store call still wipes its copy.
            self.generation += 1
            self.wipeBox(box)
            self.endCommand()
            self.state = .failed(Self.timeoutSentence)
        }
        storeTask = Task { await self.store(box, way: way, sink: sink, run: mine) }
    }

    /// Hands the token to the same save path as a pasted secret, then wipes this model's copy on
    /// every path: success, failure, a cancel during the call and a call that ran past the limit.
    /// When a new run started first, nothing is stored.
    private func store(
        _ box: SignInTokenBox, way: SignInWay, sink: any SignInTokenSink, run mine: Int
    ) async {
        guard generation == mine else {
            wipeBox(box)
            return
        }
        var token = box.data
        box.data = Data()
        if pending === box { pending = nil }
        let failure = await sink.storeToken(&token, for: way)
        wipe(&token)
        guard generation == mine else { return }
        timeout?.cancel()
        timeout = nil
        endCommand()
        state = failure.map { .failed($0) } ?? .stored
    }

    /// Ends the command and clears everything that was read. During `storing` the call that
    /// began runs to its end and sets the state; only the command and the reader go.
    public func cancel() {
        endCommand()
        if case .storing = state { return }
        generation += 1
        if let pending { wipeBox(pending) }
        if case .idle = state {} else { state = .idle }
    }

    /// Ends the command only while it runs. The view calls it when the terminal goes away, so a
    /// store call, its result or an ended run are left as they are.
    public func cancelIfRunning() {
        if case .running = state { cancel() }
    }

    /// Stops reading, ends the process and wipes the reader.
    private func endCommand() {
        pump?.cancel()
        pump = nil
        quiet?.cancel()
        quiet = nil
        process?.terminate()
        process = nil
        reader?.clear()
        reader = nil
    }

    private func wipeBox(_ box: SignInTokenBox) {
        if !box.data.isEmpty { wipe(&box.data) }
        if pending === box { pending = nil }
    }

    private func wipe(_ data: inout Data) {
        wipedLengthsForTests.append(data.count)
        Self.wipe(&data)
    }

    /// Waits for the store call of the last found token; for tests.
    func waitForStoreForTests() async { await storeTask?.value }

    /// Whether the model still holds a found token; for tests.
    var holdsTokenForTests: Bool { pending.map { !$0.data.isEmpty } ?? false }

    /// A copy of the reader's buffers, or nil without a reader; for tests.
    func readerStorageForTests() -> [UInt8]? { reader?.storageForTests() }

    nonisolated static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        data = Data()
    }
}
