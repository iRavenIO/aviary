import AviaryKit
import Foundation
import Observation

/// The two ways Settings adds a credential (plan M6b, ruling P2).
public enum CredentialChoice: String, Sendable, CaseIterable, Equatable {
    case subscription
    case apiKey

    /// The slot both choices write to.
    public static let slot = "anthropic"
    /// The command that makes the subscription token.
    public static let tokenCommand = "claude setup-token"

    public var title: String {
        switch self {
        case .subscription: "Claude subscription"
        case .apiKey: "Anthropic API key"
        }
    }

    /// The record the daemon is asked to store. The secret is not part of it.
    public var request: SetCredentialRequest {
        switch self {
        case .subscription:
            SetCredentialRequest(
                slot: Self.slot, label: title, kind: .header, header: "authorization",
                format: "Bearer {secret}", hosts: ["api.anthropic.com"])
        case .apiKey:
            SetCredentialRequest(
                slot: Self.slot, label: title, kind: .header, header: "x-api-key",
                format: "{secret}", hosts: ["api.anthropic.com"])
        }
    }
}

/// The credentials of Settings. A secret typed in the app lives in `secret`, one field. `save`
/// copies it into bytes, clears the field before the call, and wipes the bytes after it, on
/// success and on failure (ruling P3). The secret is never logged, never put in an error text,
/// never stored, and never read back: the list shows only whether a secret is stored.
@MainActor @Observable
public final class CredentialsModel {
    public private(set) var credentials: [CredentialSummary] = []
    /// The text of the secret field. Empty after every `save`.
    public var secret: String = ""
    /// The choice whose form is open, or nil.
    public var choice: CredentialChoice?
    /// The slot that waits for the one confirmation of a removal.
    public private(set) var pendingRemoval: String?
    /// One sentence, or nil.
    public private(set) var errorText: String?
    public private(set) var isBusy = false
    @ObservationIgnored private let client: (any CredentialsClient)?

    public init(client: (any CredentialsClient)?) { self.client = client }

    /// Whether a daemon client is available at all.
    public var isAvailable: Bool { client != nil }

    /// Asks the daemon for the slots.
    public func refresh() async {
        guard let client else { return }
        do {
            credentials = try await client.listCredentials()
        } catch {
            errorText = Self.sentence(error, redacting: nil)
        }
    }

    /// Opens or closes a form. The field is cleared either way. It does nothing while a call is
    /// running, so a save cannot finish into a form the person opened meanwhile.
    public func open(_ next: CredentialChoice?) {
        guard !isBusy else { return }
        secret = ""
        errorText = nil
        choice = next
    }

    /// Clears the typed secret and closes the form. The view calls it when it goes away or the
    /// app leaves the active state. The String copy that SwiftUI's secure field keeps cannot be
    /// wiped from here; this only empties what the model holds. A call that is running is left
    /// alone: `save` already cleared the field before it started.
    public func discardForm() {
        secret = ""
        errorText = nil
        if !isBusy { choice = nil }
    }

    /// Stores the typed secret in the slot of the open choice.
    public func save() async {
        guard let client, let choice, !isBusy else { return }
        let typed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else {
            secret = ""
            errorText = "Type the secret first. Nothing was stored."
            return
        }
        var bytes = Data(typed.utf8)
        // Clear the field before the call, so no path of the call can leave it filled.
        secret = ""
        errorText = nil
        isBusy = true
        defer {
            Self.wipe(&bytes)
            isBusy = false
        }
        do {
            _ = try await client.setCredential(choice.request, secret: bytes)
            self.choice = nil
            await refresh()
        } catch {
            errorText = Self.sentence(error, redacting: typed)
        }
    }

    /// Asks once. The view shows the question while `pendingRemoval` is set.
    public func askRemove(_ slot: String) { pendingRemoval = slot }

    public func cancelRemove() { pendingRemoval = nil }

    /// Removes the slot that was asked about.
    public func confirmRemove() async {
        guard let client, let slot = pendingRemoval, !isBusy else { return }
        pendingRemoval = nil
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.removeCredential(slot)
            errorText = nil
            await refresh()
        } catch {
            errorText = Self.sentence(error, redacting: nil)
        }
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
