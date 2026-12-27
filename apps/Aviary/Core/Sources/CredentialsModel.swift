import AviaryKit
import Foundation
import Observation

/// The credentials of Settings. A secret typed in the app lives in `secret`, one field. `save`
/// copies it into bytes, clears the field before the call, and wipes the bytes after it, on
/// success and on failure. The secret is never logged, never put in an error text,
/// never stored, and never read back: the list shows only whether a secret is stored.
///
/// The ways to sign in come from the daemon (`ways`). A way is saved under its own
/// slot with its own header, format and hosts, and removed by its own slot only.
@MainActor @Observable
public final class CredentialsModel: SignInTokenSink {
    public private(set) var credentials: [CredentialSummary] = []
    /// The agent whose ways are listed.
    public let agentId: String
    /// The agent's sign-in ways from the daemon, in the definition's order, each with its state.
    public private(set) var ways: [SignInWay] = []
    /// The id of the way a run takes with no value set, or nil.
    public private(set) var currentWayId: String?
    /// Raised each time the person's own action stored or linked a way (a save, a found token
    /// or a link), never by a refresh. The setup window starts its Claude Desktop step from it.
    public private(set) var storeCount = 0
    /// True once a `refresh` read the ways from the daemon.
    public private(set) var hasListedWays = false
    /// The way whose form is open, or nil.
    public private(set) var way: SignInWay?
    /// The text of the secret field. Empty after every `save`.
    public var secret: String = ""
    /// The slot that waits for the one confirmation of a removal.
    public private(set) var pendingRemoval: String?
    /// The way the removal question is about, or nil when it is about a bare slot.
    public private(set) var pendingRemovalWay: SignInWay?
    /// One sentence, or nil.
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "CredentialsModel") }
    }
    /// The tone of `errorText`: `.failure` when an action failed, `.notice` when nothing was
    /// done and the person only has to act (an empty field). Read it only while `errorText`
    /// is set.
    public private(set) var errorTone: ActionTone = .failure
    /// One sentence after a save, link or removal that worked, or nil. It names the way's
    /// title or the slot, never a secret. Cleared when a new action starts or a form opens.
    public private(set) var successText: String?
    public private(set) var isBusy = false
    /// The id of the link way being chosen while its call runs, or nil.
    public private(set) var linkingWayId: String?
    /// Calls that wait for the running one to end (a found token waits).
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let client: (any CredentialsClient)?
    @ObservationIgnored private let waysClient: (any SignInWaysClient)?

    /// - Parameters:
    ///   - client: the credential calls. When it also lists sign-in ways (the live client does),
    ///     the ways come from the daemon.
    ///   - agentId: the agent whose ways are listed; by default the agent chosen in Setup, else
    ///     the catalog's default agent.
    public init(
        client: (any CredentialsClient)?, agentId: String = SetupModel.defaultAgentId()
    ) {
        self.client = client
        self.waysClient = client as? any SignInWaysClient
        self.agentId = agentId
    }

    /// Whether a daemon client is available at all.
    public var isAvailable: Bool { client != nil }

    /// Asks the daemon for the slots and the ways.
    public func refresh() async {
        guard let client else { return }
        do {
            credentials = try await client.listCredentials()
        } catch {
            showError(Self.sentence(error, redacting: nil))
        }
        if let waysClient {
            do {
                let reply = try await waysClient.signInWays(SignInWaysRequest(agentId: agentId))
                ways = reply.ways
                currentWayId = reply.current
                hasListedWays = true
            } catch {
                // The slots still show; the ways keep their last answer.
            }
        }
    }

    /// Whether the agent is connected: a run has a way it can take.
    public var isConnected: Bool { currentWayId != nil }

    /// The way a run takes now, as last listed, or nil.
    public var currentWay: SignInWay? { ways.first { $0.id == currentWayId } }

    /// "Disconnect": asks once to remove the secret of the way a run takes now, with
    /// the same question and removal as "Sign out". Returns false, and asks nothing, when that
    /// way holds no secret.
    @discardableResult public func askDisconnect() -> Bool {
        guard let way = currentWay, way.state != .empty, !isBusy else { return false }
        askRemove(way: way)
        return pendingRemoval != nil
    }

    /// The line a view shows for the state of a way.
    public static func stateText(_ way: SignInWay) -> String {
        switch way.state {
        case .stored: "Stored."
        case .storedInOldSlot:
            "Stored in the old slot \(way.credential). Set it again to store it as \(way.slot)."
        case .empty: "Not set."
        }
    }

    /// Opens or closes the form of a way. The field is cleared either way. It does nothing while
    /// a call is running, so a save cannot finish into a form the person opened meanwhile.
    public func openWay(_ next: SignInWay?) {
        guard !isBusy else { return }
        secret = ""
        errorText = nil
        successText = nil
        way = next
    }

    /// Clears the typed secret and closes the form. The view calls it when it goes away or the
    /// app leaves the active state. The String copy that SwiftUI's secure field keeps cannot be
    /// wiped from here; this only empties what the model holds. A call that is running is left
    /// alone: `save` already cleared the field before it started.
    public func discardForm() {
        secret = ""
        errorText = nil
        if !isBusy { way = nil }
    }

    /// The record the daemon is asked to store for a way. The secret is not part of it.
    static func request(for way: SignInWay) -> SetCredentialRequest {
        SetCredentialRequest(
            slot: way.slot, label: way.title, kind: .header, header: way.header,
            format: way.format, hosts: way.hosts)
    }

    /// Stores the typed secret under the open way's slot.
    public func save() async {
        guard let way else { return }
        let request = Self.request(for: way)
        guard let client, !isBusy else { return }
        let typed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        successText = nil
        guard !typed.isEmpty else {
            secret = ""
            showError("Type the secret first. Nothing was stored.", tone: .notice)
            return
        }
        var bytes = Data(typed.utf8)
        // Clear the field before the call, so no path of the call can leave it filled.
        secret = ""
        errorText = nil
        isBusy = true
        defer {
            Self.wipe(&bytes)
            setIdle()
        }
        do {
            _ = try await client.setCredential(request, secret: bytes)
            self.way = nil
            await refresh()
            storeCount += 1
            // Built from the way's title only, never from the typed text.
            successText = "\(way.title) is stored."
        } catch {
            showError(Self.sentence(error, redacting: typed))
        }
    }

    /// Stores a token that the setup command printed, the way a pasted secret is stored. The
    /// bytes are overwritten before this returns. Returns nil on success, else one sentence.
    public func storeToken(_ token: inout Data, for way: SignInWay) async -> String? {
        defer { Self.wipe(&token) }
        guard let client else { return "The Aviary service is not available." }
        // A found token is not thrown away because another call is open: it waits for that call.
        await waitUntilIdle()
        isBusy = true
        // The sign-in area shows its own result line for a found token.
        successText = nil
        defer { setIdle() }
        do {
            _ = try await client.setCredential(Self.request(for: way), secret: token)
            errorText = nil
            if self.way?.id == way.id { self.way = nil }
            await refresh()
            storeCount += 1
            return nil
        } catch {
            let text = Self.sentence(error, redactingBytes: token)
            showError(text)
            return text
        }
    }

    /// Chooses a way that links to a sign-in kept on this Mac. The
    /// daemon reads the linked item once, so macOS may ask now, and stores only the fact that
    /// the way is chosen. No secret passes through the app. The reply is the new list; a failed
    /// read leaves its sentence as the way's `note`. A second call while one runs does nothing.
    public func link(_ way: SignInWay) async {
        guard way.setup.isLink, let waysClient, !isBusy else { return }
        // Choosing the link closes any open paste form.
        secret = ""
        self.way = nil
        errorText = nil
        successText = nil
        isBusy = true
        linkingWayId = way.id
        defer {
            linkingWayId = nil
            setIdle()
        }
        do {
            let reply = try await waysClient.signInWays(
                SignInWaysRequest(agentId: agentId, link: way.id))
            ways = reply.ways
            currentWayId = reply.current
            if let client, let listed = try? await client.listCredentials() {
                credentials = listed
            }
            // A failed read comes back as the way's note, which its row shows; only a clean
            // answer is a success.
            if note(of: way.id) == nil {
                successText = "\(way.title) is linked."
                storeCount += 1
            }
        } catch {
            let text = Self.sentence(error, redacting: nil)
            // The daemon keeps the sentence of a failed read as the way's note: list again so
            // the row shows it, and do not repeat it under the rows.
            await refresh()
            if note(of: way.id) == text {
                errorText = nil
            } else {
                showError(text)
            }
        }
    }

    /// The note of a way as last listed: one plain sentence when the last read of a linked
    /// sign-in failed, else nil. Never a secret.
    public func note(of wayId: String) -> String? {
        ways.first { $0.id == wayId }?.note
    }

    /// Returns once no call is running. Several waiters take turns: each one checks again.
    private func waitUntilIdle() async {
        while isBusy {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    /// Ends the running call and wakes the calls that wait for it.
    private func setIdle() {
        isBusy = false
        let waiting = idleWaiters
        idleWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Asks once. The view shows the question while `pendingRemoval` is set.
    public func askRemove(_ slot: String) {
        pendingRemoval = slot
        pendingRemovalWay = nil
    }

    /// Asks once to remove a way's secret: its own slot, or the old slot when that is where it
    /// is stored. Nothing is asked for a way that holds no secret.
    public func askRemove(way: SignInWay) {
        switch way.state {
        case .stored: pendingRemoval = way.slot
        case .storedInOldSlot: pendingRemoval = way.credential
        case .empty: return
        }
        pendingRemovalWay = way
    }

    public func cancelRemove() {
        pendingRemoval = nil
        pendingRemovalWay = nil
    }

    /// Removes the slot that was asked about.
    public func confirmRemove() async {
        guard let client, let slot = pendingRemoval, !isBusy else { return }
        let title = pendingRemovalWay?.title
        pendingRemoval = nil
        pendingRemovalWay = nil
        successText = nil
        isBusy = true
        defer { setIdle() }
        do {
            _ = try await client.removeCredential(slot)
            errorText = nil
            await refresh()
            successText = title.map { "\($0) is removed." } ?? "The secret in \(slot) is removed."
        } catch {
            showError(Self.sentence(error, redacting: nil))
        }
    }

    /// Shows one sentence under the rows with its tone.
    private func showError(_ text: String, tone: ActionTone = .failure) {
        errorTone = tone
        errorText = text
    }

    /// One sentence for the person. The text of a daemon error is used, with the secret taken
    /// out should it ever appear in it; any other error gets a fixed sentence.
    nonisolated static func sentence(_ error: Error, redacting secret: String?) -> String {
        var text: String
        if let known = error as? AviaryError {
            text = known.message.replacingOccurrences(of: "\n", with: " ")
        } else {
            text = "The Aviary service could not do that."
        }
        if let secret, !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[removed]")
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { text = "The Aviary service could not do that." }
        return text
    }

    /// The same sentence, with the secret taken out by comparing bytes, so no `String` copy of the
    /// secret is made. The message itself came from the daemon and is not ours to wipe.
    nonisolated static func sentence(_ error: Error, redactingBytes secret: Data) -> String {
        guard !secret.isEmpty, let known = error as? AviaryError else {
            return sentence(error, redacting: nil)
        }
        var message = Data(known.message.utf8)
        let marker = Data("[removed]".utf8)
        var start = message.startIndex
        while start < message.endIndex,
            let found = message.range(of: secret, in: start..<message.endIndex)
        {
            message.replaceSubrange(found, with: marker)
            start = found.lowerBound + marker.count
        }
        return sentence(
            AviaryError(known.code, message: String(decoding: message, as: UTF8.self)),
            redacting: nil)
    }

    /// Overwrites the bytes and empties them, where the language allows.
    nonisolated static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress {
                _ = memset_s(base, buffer.count, 0, buffer.count)
            }
        }
        data = Data()
    }
}
