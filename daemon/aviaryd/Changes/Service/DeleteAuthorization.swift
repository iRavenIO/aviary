import AviaryKit
import Foundation
import Security

/// Checks the administrator's authorisation that a run's delete carries.
///
/// The app obtains the right `system.privilege.admin` with the system dialog and sends the
/// 32-byte external form of its reference. The daemon only checks it; it never shows a dialog.
/// The password is a deliberate step for the person, not a barrier against software running as
/// the same user: such software can show the same dialog.
public protocol DeleteAuthorizationChecking: Sendable {
    /// True only when `form` names a reference that already holds `right`.
    func holdsRight(_ right: String, form: Data) -> Bool
}

/// The real check: a reference made from the external form, then
/// `AuthorizationCopyRights` for the right with `extendRights` and without
/// `interactionAllowed`. It succeeds only when the app's reference went through the dialog.
public struct SystemDeleteAuthorization: DeleteAuthorizationChecking {
    public init() {}

    public func holdsRight(_ right: String, form: Data) -> Bool {
        guard form.count == MemoryLayout<AuthorizationExternalForm>.size else { return false }
        var external = AuthorizationExternalForm()
        withUnsafeMutableBytes(of: &external.bytes) { $0.copyBytes(from: form) }
        var reference: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&external, &reference) == errAuthorizationSuccess,
            let reference
        else { return false }
        // The reference is the app's; the daemon drops its own handle and leaves the rights.
        defer { AuthorizationFree(reference, []) }
        let status = right.withCString { name -> OSStatus in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(reference, &rights, nil, [.extendRights], nil)
            }
        }
        return status == errAuthorizationSuccess
    }
}

extension ChangeService {
    /// The length of an external form (`kAuthorizationExternalFormLength`).
    public static let authorizationFormLength = 32

    /// Refuses a delete whose request carries no authorisation, one of the wrong length, or
    /// one that does not hold `DeleteRunRequest.adminRight`. Nothing is read or changed first.
    func refuseUnauthorised(_ request: DeleteRunRequest) throws(AviaryError) {
        // The error code of a refused authorisation; `invalidState` as for the
        // other refusals of a delete, since the protocol has no code for it.
        guard let form = request.authorization, form.count == Self.authorizationFormLength,
            deleteAuthorization.holdsRight(DeleteRunRequest.adminRight, form: form)
        else {
            throw AviaryError(
                .invalidState,
                message: "Deleting a run needs an administrator's name and password.")
        }
    }
}
