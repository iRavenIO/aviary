import AviaryCredentials
import AviaryImages
import AviaryKit
import Foundation

// Premium plan ruling G5: a way that links to a Keychain item another program keeps on this
// Mac. Its slot holds only `HostKeychainLink.markerText`; the run start reads the item instead.

extension RunAgentCredential.Choice {
    /// True for a way of setup `hostKeychain` or `hostFile`: its slot holds only the marker.
    public var isLink: Bool {
        switch setup {
        case .hostKeychain, .hostFile: return true
        case .paste, .hostCommand: return false
        }
    }

    /// The allowed source and token prefix of a link way, nil for any other way or for an item
    /// the daemon does not read.
    public var linkSource: (source: HostKeychainSource, tokenPrefix: String)? {
        guard case .hostKeychain(let item, let prefix) = setup,
            let source = HostKeychainSource.allowed(
                service: item.service, tokenPath: item.tokenPath,
                expiresAtPath: item.expiresAtPath)
        else { return nil }
        return (source, prefix)
    }
}

enum RunHostKeychain {
    /// The secret a run sends for one slot, and when it ends when that is known.
    struct Resolved {
        let secret: Secret
        /// The expiry of a token read from a linked item, for a later refresh. Nil for a
        /// stored secret.
        let expiresAt: Date?
        /// The values of a sign-in file that are not secret (stage F), nil for any other way.
        var account: RunHostFile.Account? = nil
    }

    /// The secret a run sends for a slot read by `choice` (nil when no sign-in way picked it).
    /// A link way sends the token read from the item now, without a prompt: `stored` must be
    /// the marker, so a value pasted into the slot by hand is never sent in place of the link.
    /// Any other way sends `stored`, but never the marker: only a link way resolves it, so it
    /// cannot go upstream.
    static func resolve(
        _ choice: RunAgentCredential.Choice?, slot: String, stored: Secret,
        links: HostKeychainLinks, files: RunHostFile.Reader = .live
    ) throws(AviaryError) -> Resolved {
        guard let choice, choice.isLink else {
            guard !HostKeychainLink.isMarker(stored) else {
                throw AviaryError(
                    .configInvalid,
                    message: "The credential slot \(slot) holds a link to a sign-in of this Mac, "
                        + "but no way that reads it was chosen. Choose the way again.")
            }
            return Resolved(secret: stored, expiresAt: nil)
        }
        guard HostKeychainLink.isMarker(stored) else {
            throw AviaryError(
                .configInvalid,
                message: "The credential slot \(slot) holds a value, but its sign-in way "
                    + "\(choice.id) reads the sign-in of this Mac, so the value is not used. "
                    + "Choose the way again.")
        }
        if case .hostFile = choice.setup {
            guard let file = choice.fileSource else { throw RunHostFile.notAllowed() }
            let token = try files.read(file.item, tokenPrefix: file.tokenPrefix)
            return Resolved(
                secret: token.secret, expiresAt: token.expiresAt, account: token.account)
        }
        guard let link = choice.linkSource else { throw HostKeychainLink.notAllowed() }
        let token = try links.read(
            link.source, tokenPrefix: link.tokenPrefix, slot: slot, mode: .withoutPrompt)
        return Resolved(secret: token.secret, expiresAt: token.expiresAt)
    }
}
