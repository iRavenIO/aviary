import AviaryKit
import Foundation
import Observation

// One golden image session in the app (premium plan E6a, sections 1.9 and 1.12): start the
// session VM, wait until it is ready, a root shell in it, then Create or Cancel. The order of
// the calls is that of `aviary image golden new` and `edit`. The shell goes through `RunShells`,
// so the sheet shows it with the same terminal view as a run's shell, and the guest's output is
// guarded by `TerminalLink` there.

/// The model of the session sheet. Every text from the daemon is kept as one plain line.
@MainActor @Observable public final class ImageSessionModel: Identifiable {
    /// Where the session is.
    public enum Phase: Equatable, Sendable {
        /// The daemon starts the session VM.
        case starting
        /// The shell is open; the person prepares the image.
        case ready
        /// Create runs: the daemon checks the image, stops the VM and seals its disk.
        case sealing
        /// Create found files that may hold credentials. The person may create anyway.
        case foundFiles([String])
        /// The golden image was made.
        case done(version: String, imageId: CustomImageID)
        /// The agent user has root rights in the image: Create is refused, with no "anyway".
        case privilegeFault(String)
        /// The session failed; the text is one plain sentence.
        case failed(String)
        /// The session was cancelled.
        case cancelled
    }

    /// The step bar of the sheet: starting, ready, sealing, done.
    public enum Step: Int, CaseIterable, Sendable {
        case starting, ready, sealing, done

        public var title: String {
            switch self {
            case .starting: "Start"
            case .ready: "Prepare"
            case .sealing: "Seal"
            case .done: "Done"
            }
        }
    }

    /// The sentence of a privilege fault (section 1.12, step 2).
    nonisolated static func privilegeText(_ fault: String) -> String {
        "The agent user has root rights in the image (\(GoldenImagesModel.plain(fault))). "
            + "Nothing was saved."
    }

    public let request: StartImageSessionRequest
    public private(set) var phase: Phase = .starting
    public private(set) var sessionId: BuildID?
    /// The shell terminal of the session, shown with the run shell's view.
    public let shells: RunShells
    /// The id of the session's shell in `shells`, once it was asked for.
    public private(set) var shellId: Int?
    /// The tag field of Create. Empty keeps the session's tag.
    public var tagDraft: String
    /// Why the typed tag is refused, if it is.
    public private(set) var tagError: String?

    @ObservationIgnored private let client: any GoldenImagesClient
    @ObservationIgnored private let pause: @Sendable () async -> Void
    @ObservationIgnored private let shellClient: SessionShellClient
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var cancelSent = false

    /// - Parameters:
    ///   - pause: the wait between two status reads while the session starts.
    ///   - sourceTag: the tag of the golden image an Edit starts from, shown in the tag field.
    public init(
        client: any GoldenImagesClient, request: StartImageSessionRequest,
        sourceTag: CustomImageTag? = nil,
        pause: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    ) {
        self.client = client
        self.request = request
        self.pause = pause
        tagDraft = (request.tag ?? sourceTag)?.rawValue ?? ""
        let shellClient = SessionShellClient(client: client)
        self.shellClient = shellClient
        shells = RunShells(client: shellClient)
    }

    /// The key of the session's shell part in `shells`.
    public var shellKey: String { sessionId?.rawValue ?? "image-session" }

    /// The step the step bar marks.
    public var step: Step {
        switch phase {
        case .starting: .starting
        case .ready, .foundFiles, .privilegeFault, .failed, .cancelled: .ready
        case .sealing: .sealing
        case .done: .done
        }
    }

    /// True while Create can be pressed.
    public var canCreate: Bool { phase == .ready }

    /// True once the session is over: done, refused for good, failed or cancelled.
    public var isOver: Bool {
        switch phase {
        case .done, .failed, .cancelled, .privilegeFault: true
        case .starting, .ready, .sealing, .foundFiles: false
        }
    }

    // MARK: Start

    /// Starts the session, waits until it is ready, then opens the shell. A failure ends in
    /// `.failed` and the session is cancelled.
    public func start() async {
        guard phase == .starting, sessionId == nil, !closed else { return }
        let started: ImageSessionStarted
        do {
            started = try await client.startImageSession(request)
        } catch {
            phase = .failed(GoldenImagesModel.sentence(error))
            return
        }
        sessionId = started.sessionId
        shellClient.sessionId = started.sessionId
        if closed {
            await sendCancel()
            return
        }
        while !closed {
            let status: ImageSessionStatusReply
            do {
                status = try await client.imageSessionStatus(started.sessionId)
            } catch {
                guard !closed else { return }
                phase = .failed(GoldenImagesModel.sentence(error))
                await sendCancel()
                return
            }
            guard !closed else { return }
            switch status.state {
            case .ready:
                phase = .ready
                openShell()
                return
            case .starting:
                await pause()
            case .failed, .done, .sealing:
                let why = status.message.map(GoldenImagesModel.plain) ?? ""
                phase = .failed(
                    "The golden image session could not start"
                        + (why.isEmpty ? "." : ": " + GoldenImagesModel.sentenceEnd(why)))
                await sendCancel()
                return
            }
        }
    }

    private func openShell() {
        guard shellId == nil else { return }
        shells.addShell(runId: shellKey)
        shellId = shells.shells(of: shellKey).last?.id
    }

    // MARK: Create

    /// True when Create takes the tag field: an Edit keeps the tag of its series (the daemon
    /// refuses another one), so its field only shows it.
    public var tagEditable: Bool { request.mode == .new }

    /// Create with the tag field. The found files stop it once; `createAnyway` sends it again
    /// with their permission. The daemon has closed the shell by then, so the only ways on are
    /// Create anyway and Cancel, as in the CLI.
    public func create() async {
        guard phase == .ready else { return }
        let text = tagEditable ? tagDraft.trimmingCharacters(in: .whitespaces) : ""
        var tag: CustomImageTag?
        if !text.isEmpty {
            guard let checked = CustomImageTag(text) else {
                tagError = CustomImageTag.ruleMessage
                return
            }
            tag = checked
        }
        tagError = nil
        await send(tag: tag, allowFoundFiles: false)
    }

    /// Create after the person saw the found files and agreed.
    public func createAnyway() async {
        guard case .foundFiles = phase else { return }
        let text = tagEditable ? tagDraft.trimmingCharacters(in: .whitespaces) : ""
        await send(tag: text.isEmpty ? nil : CustomImageTag(text), allowFoundFiles: true)
    }

    private func send(tag: CustomImageTag?, allowFoundFiles: Bool) async {
        guard let sessionId, !closed else { return }
        phase = .sealing
        let reply: CreateCustomImageReply
        do {
            reply = try await client.createCustomImage(
                CreateCustomImageRequest(
                    sessionId: sessionId, tag: tag, allowFoundFiles: allowFoundFiles))
        } catch {
            phase = .failed(GoldenImagesModel.sentence(error))
            await sendCancel()
            return
        }
        if let fault = reply.privilegeFault {
            phase = .privilegeFault(Self.privilegeText(fault))
            endShell()
            return
        }
        if let image = reply.imageId {
            phase = .done(version: GoldenImagesModel.plain(reply.version ?? ""), imageId: image)
            endShell()
            return
        }
        guard !allowFoundFiles, !reply.foundFiles.isEmpty else {
            phase = .failed("The daemon did not create the golden image.")
            await sendCancel()
            return
        }
        phase = .foundFiles(reply.foundFiles.map(GoldenImagesModel.plain))
    }

    // MARK: Close

    /// The sheet closes: a session that made no image is cancelled, and the shell ends.
    public func close() async {
        guard !closed else { return }
        closed = true
        endShell()
        if case .done = phase { return }
        if sessionId != nil { await sendCancel() }
        if case .failed = phase { return }
        if case .privilegeFault = phase { return }
        phase = .cancelled
    }

    private func endShell() {
        if let shellId { shells.close(shellId, runId: shellKey) }
        shellId = nil
    }

    private func sendCancel() async {
        guard let sessionId, !cancelSent else { return }
        cancelSent = true
        endShell()
        try? await client.cancelImageSession(sessionId)
    }

    // MARK: Previews

    /// For render tests: a sheet in `phase` with no daemon behind it.
    public func setPreview(phase: Phase, sessionId: BuildID? = nil) {
        self.phase = phase
        self.sessionId = sessionId
    }
}

/// Hands the session's shell to `RunShells`: its run key is the session's, and every open
/// asks for a shell of the one session.
final class SessionShellClient: ShellClient, @unchecked Sendable {
    private let client: any GoldenImagesClient
    private let lock = NSLock()
    private var _sessionId: BuildID?

    init(client: any GoldenImagesClient) { self.client = client }

    var sessionId: BuildID? {
        get { lock.withLock { _sessionId } }
        set { lock.withLock { _sessionId = newValue } }
    }

    func openShell(runId: String, rows: Int, columns: Int) async throws -> TerminalLink {
        guard let sessionId else {
            throw AviaryError(.invalidState, message: "The golden image session has not started.")
        }
        return try await client.openImageSessionShell(sessionId, rows: rows, columns: columns)
    }
}
