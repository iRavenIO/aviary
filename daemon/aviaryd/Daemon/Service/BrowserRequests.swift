import AviaryCredentials
import AviaryKit
import AviaryRuns
import Foundation

/// The browser calls of protocol 46: a Running run's browser
/// through the coordinator.
protocol BrowserServing: Sendable {
    func state(run: RunID) async throws(AviaryError) -> BrowserStateReply
    func frames(run: RunID, afterSeq: Int) async throws(AviaryError) -> BrowserFramesReply
    func watch(run: RunID, _ watch: BrowserWatch) async throws(AviaryError)
    func input(run: RunID, _ input: BrowserInput) async throws(AviaryError)
    func action(run: RunID, _ action: BrowserAction) async throws(AviaryError)
    func dialogAnswer(run: RunID, _ answer: BrowserDialogAnswer) async throws(AviaryError)
    func fileChooserAnswer(run: RunID, _ answer: BrowserFileChooserAnswer) async throws(AviaryError)
    func authAnswer(run: RunID, _ answer: BrowserAuthAnswer) async throws(AviaryError)
    func lock(run: RunID, held: Bool) async throws(AviaryError)
    /// Keeps a typed password and pushes it to the run's injector (`SetBrowserSecret`).
    /// `field` names the page field typed into one keystroke at a time; `drop` removes it.
    func secret(
        run: RunID, host: String, user: String, fake: String, secret: Secret, target: String,
        field: String, drop: Bool
    )
        async throws(AviaryError)
    /// The kept sign-ins, after saving `keep` when it is given.
    func signIns(keep: BrowserKeepTimes?, startPage: String?) async throws(AviaryError)
        -> BrowserSignInsReply
    /// Clears a scope, or one site of it. Returns how many cookies went.
    func removeSignIns(scope: String, site: String?) async throws(AviaryError) -> Int
}

/// The default: every call answers "not available".
struct UnavailableBrowser: BrowserServing {
    private static var error: AviaryError {
        AviaryError(.invalidState, message: "The agent browser is not available in this build.")
    }

    func state(run: RunID) async throws(AviaryError) -> BrowserStateReply { throw Self.error }
    func frames(run: RunID, afterSeq: Int) async throws(AviaryError) -> BrowserFramesReply {
        throw Self.error
    }
    func watch(run: RunID, _ watch: BrowserWatch) async throws(AviaryError) { throw Self.error }
    func input(run: RunID, _ input: BrowserInput) async throws(AviaryError) { throw Self.error }
    func action(run: RunID, _ action: BrowserAction) async throws(AviaryError) {
        throw Self.error
    }
    func dialogAnswer(run: RunID, _ answer: BrowserDialogAnswer) async throws(AviaryError) {
        throw Self.error
    }
    func fileChooserAnswer(run: RunID, _ answer: BrowserFileChooserAnswer)
        async throws(AviaryError)
    {
        throw Self.error
    }
    func authAnswer(run: RunID, _ answer: BrowserAuthAnswer) async throws(AviaryError) {
        throw Self.error
    }
    func lock(run: RunID, held: Bool) async throws(AviaryError) { throw Self.error }
    func secret(
        run: RunID, host: String, user: String, fake: String, secret: Secret, target: String,
        field: String, drop: Bool
    )
        async throws(AviaryError)
    {
        throw Self.error
    }
    func signIns(keep: BrowserKeepTimes?, startPage: String?) async throws(AviaryError)
        -> BrowserSignInsReply
    {
        throw Self.error
    }
    func removeSignIns(scope: String, site: String?) async throws(AviaryError) -> Int {
        throw Self.error
    }
}

/// The live calls.
struct LiveBrowser: BrowserServing {
    let coordinator: RunCoordinator

    func state(run: RunID) async throws(AviaryError) -> BrowserStateReply {
        try await coordinator.browserState(runId: run)
    }
    func frames(run: RunID, afterSeq: Int) async throws(AviaryError) -> BrowserFramesReply {
        try await coordinator.browserFrames(runId: run, afterSeq: afterSeq)
    }
    func watch(run: RunID, _ watch: BrowserWatch) async throws(AviaryError) {
        try await coordinator.browserWatch(runId: run, watch: watch)
    }
    func input(run: RunID, _ input: BrowserInput) async throws(AviaryError) {
        try await coordinator.browserInput(runId: run, input: input)
    }
    func action(run: RunID, _ action: BrowserAction) async throws(AviaryError) {
        try await coordinator.browserAction(runId: run, action: action)
    }
    func dialogAnswer(run: RunID, _ answer: BrowserDialogAnswer) async throws(AviaryError) {
        try await coordinator.browserDialogAnswer(runId: run, answer: answer)
    }
    func fileChooserAnswer(run: RunID, _ answer: BrowserFileChooserAnswer)
        async throws(AviaryError)
    {
        try await coordinator.browserFileChooserAnswer(runId: run, answer: answer)
    }
    func authAnswer(run: RunID, _ answer: BrowserAuthAnswer) async throws(AviaryError) {
        try await coordinator.browserAuthAnswer(runId: run, answer: answer)
    }
    func lock(run: RunID, held: Bool) async throws(AviaryError) {
        try await coordinator.browserLock(runId: run, held: held)
    }
    func secret(
        run: RunID, host: String, user: String, fake: String, secret: Secret, target: String,
        field: String, drop: Bool
    )
        async throws(AviaryError)
    {
        try await coordinator.browserSecret(
            runId: run, host: host, user: user, fake: fake, secret: secret, target: target,
            field: field, drop: drop)
    }
    func signIns(keep: BrowserKeepTimes?, startPage: String?) async throws(AviaryError)
        -> BrowserSignInsReply
    {
        try await coordinator.browserSignInList(keep: keep, startPage: startPage)
    }
    func removeSignIns(scope: String, site: String?) async throws(AviaryError) -> Int {
        try await coordinator.removeBrowserSignIns(scope: scope, site: site)
    }
}

/// Decodes the browser requests. A refused request names no value it was given; the fields
/// are checked again by `HostBrowserMessage` before anything reaches the VM.
enum BrowserRequests {
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws(AviaryError) -> T {
        guard data.count <= BrowserCallLimits.requestBytes else {
            throw AviaryError(.invalidState, message: "The request is too large.")
        }
        do {
            return try XPCEnvelope.decode(type, from: data)
        } catch {
            throw AviaryError(.invalidState, message: "The request is not valid.")
        }
    }

    /// `afterSeq` is a picture number: 0 or more.
    static func checkAfterSeq(_ after: Int) throws(AviaryError) {
        guard after >= 0 else {
            throw AviaryError(.invalidState, message: "The request is not valid.")
        }
    }
}
