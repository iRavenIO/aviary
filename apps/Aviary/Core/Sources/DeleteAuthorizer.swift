import AviaryKit
import Foundation
import Security

/// Leave for one action that needs an administrator. It holds the reference the system dialog
/// extended, so its external form stays valid until `close`; or nothing, while the lock is open.
public final class DeleteAuthorizationGrant: @unchecked Sendable {
    /// The 32-byte external form the request carries; nil while the lock is open.
    public let form: Data?
    private let lock = NSLock()
    private var release: (() -> Void)?

    public init(form: Data?, release: (() -> Void)? = nil) {
        self.form = form
        self.release = release
    }

    /// Frees the reference and its rights. A second call does nothing.
    public func close() {
        let done = lock.withLock { () -> (() -> Void)? in
            defer { release = nil }
            return release
        }
        done?()
    }

    deinit { release?() }
}

/// What asking for the authorisation gave.
public enum DeleteAuthorizationResult: Sendable {
    case granted(DeleteAuthorizationGrant)
    /// The person chose Cancel: nothing is sent and no error is shown.
    case cancelled
    /// The dialog could not be shown or the right was refused; the text says why.
    case failed(String)
}

/// Asks the person for an administrator's name and password before a delete. Tests inject
/// their own; the app uses `SystemDeleteAuthorizer`.
public protocol DeleteAuthorizing: Sendable {
    func authorize() async -> DeleteAuthorizationResult
}

/// The authoriser of a model that cannot delete (a test or a refused start): every request
/// fails, and no dialog is shown.
public struct UnavailableDeleteAuthorizer: DeleteAuthorizing {
    public init() {}

    public func authorize() async -> DeleteAuthorizationResult {
        .failed("Deleting a run needs an administrator's name and password.")
    }
}

/// `AuthorizationCopyRights` for `system.privilege.admin` with `interactionAllowed`
/// and `extendRights`, so the system shows its dialog; then the reference's external form.
///
/// The password is a deliberate step for the person, not a barrier against software running
/// as the same user: such software can show the same dialog.
public struct SystemDeleteAuthorizer: DeleteAuthorizing {
    public init() {}

    public func authorize() async -> DeleteAuthorizationResult {
        // The dialog blocks its thread until the person answers; keep it off the main actor.
        await Task.detached(priority: .userInitiated) { Self.ask() }.value
    }

    static func ask() -> DeleteAuthorizationResult {
        var made: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &made) == errAuthorizationSuccess, let made else {
            return .failed("The administrator's authorisation could not be asked for.")
        }
        let reference = SendableReference(made)
        let status = DeleteRunRequest.adminRight.withCString { name -> OSStatus in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(
                    made, &rights, nil, [.interactionAllowed, .extendRights], nil)
            }
        }
        guard status == errAuthorizationSuccess else {
            reference.free()
            if status == errAuthorizationCanceled { return .cancelled }
            return .failed("The administrator's name and password were not accepted.")
        }
        var external = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(made, &external) == errAuthorizationSuccess else {
            reference.free()
            return .failed("The administrator's authorisation could not be passed on.")
        }
        let form = withUnsafeBytes(of: external.bytes) { Data($0) }
        return .granted(DeleteAuthorizationGrant(form: form, release: { reference.free() }))
    }
}

/// An `AuthorizationRef` freed once, with its rights destroyed.
private final class SendableReference: @unchecked Sendable {
    private let reference: AuthorizationRef
    init(_ reference: AuthorizationRef) { self.reference = reference }
    func free() { AuthorizationFree(reference, [.destroyRights]) }
}
