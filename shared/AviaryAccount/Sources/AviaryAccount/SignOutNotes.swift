import Foundation

/// Remembered outside the Keychain: a sign-out whose session the Keychain did not let the app remove,
/// so that the next start does not sign in again. It holds names of servers, no secret.
public protocol SignOutNotes: Sendable {
    func isNoted(_ name: String) -> Bool
    func note(_ name: String, _ on: Bool)
}

/// The notes in the app's preferences, under the Keychain service of the build.
public struct DefaultsSignOutNotes: SignOutNotes {
    private let service: String

    public init(service: String) { self.service = service }

    private func key(_ name: String) -> String { "signedOut \(service) \(name)" }

    public func isNoted(_ name: String) -> Bool { UserDefaults.standard.bool(forKey: key(name)) }

    public func note(_ name: String, _ on: Bool) {
        if on {
            UserDefaults.standard.set(true, forKey: key(name))
        } else {
            UserDefaults.standard.removeObject(forKey: key(name))
        }
    }
}
