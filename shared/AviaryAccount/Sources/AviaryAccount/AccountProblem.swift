import Odin

/// What went wrong, as the app shows it. It holds no text of the server and no value that was sent.
public enum AccountProblem: Error, Sendable, Equatable {
    case serverNotReady
    case noUsableSignIn
    case wrongCredentials
    case wrongCode
    case tooManyTries(retryAfterSeconds: Int?)
    case addressNotProven
    case tookTooLong
    /// Somebody else set the password, and the person has not chosen their own yet.
    case ownPasswordNeeded
    case registrationClosed
    case addressDomainNotAllowed
    case signInNotAllowedForApp
    /// The server does not know the client id, or it is not a server for sign-in.
    case appUnknown
    /// The field the server named, only when it is one the app has.
    case invalidInput(field: String?)
    case signInAgain
    case notSignedIn
    case notAllowed
    case mailNotSent
    case providerUnavailable
    case serverUnavailable
    case unreachable
    case cancelled
    case keychainUnavailable
    case unexpected

    /// What a person can do.
    public var advice: String {
        switch self {
        case .serverNotReady: "This server is not ready for sign-in. Ask the person who runs it."
        case .noUsableSignIn:
            "This server has no sign-in the app can use. Ask the person who runs it."
        case .wrongCredentials: "The address or the password is wrong. Try again."
        case .wrongCode: "The code is wrong. Enter the newest code."
        case .tooManyTries: "Too many tries. Wait, then try again."
        case .addressNotProven: "Open the link in the mail to prove your address."
        case .tookTooLong: "The sign-in took too long. Begin again."
        case .ownPasswordNeeded: "Choose your own password on the sign-in page first."
        case .registrationClosed:
            "You cannot create an account here. With an invitation, open its link in a browser, then sign in."
        case .addressDomainNotAllowed: "This server does not take addresses of this domain."
        case .signInNotAllowedForApp:
            "This server does not allow the app to sign in. Ask the person who runs it."
        case .appUnknown:
            "This server does not know the app. Check the server's address, or ask its administrator."
        case .invalidInput(field: "password"): "Choose a password of 10 to 256 characters."
        case .invalidInput: "Check what you entered."
        case .signInAgain: "Sign in again or give your password, then repeat."
        case .notSignedIn: "Sign in again."
        case .notAllowed: "The server does not allow this for your account."
        case .mailNotSent:
            "The server could not send the mail. Try later or ask the person who runs it."
        case .providerUnavailable: "The sign-in provider does not answer. Try later."
        case .serverUnavailable: "The server has a fault. Try later."
        case .unreachable: "The server cannot be reached. Check the network and the address."
        case .cancelled: "The sign-in was stopped."
        case .keychainUnavailable:
            "The Keychain is locked, or it did not let the app read or keep the sign-in. Unlock the Mac and try again."
        case .unexpected:
            "The server answered in a way the app does not know. Update the app or try later."
        }
    }

    private static let fields: Set = ["email", "password", "display_name", "code", "invite"]

    static func from(_ error: any Error) -> AccountProblem {
        if let problem = error as? AccountProblem { return problem }
        if error is SessionStoreProblem { return .keychainUnavailable }
        if error is CancellationError { return .cancelled }
        guard let error = error as? OdinError else { return .unexpected }
        switch error.reason {
        case .storeUnavailable: return .keychainUnavailable
        case .signInCancelled: return .cancelled
        case .signInAgain: return .signInAgain
        default: break
        }
        switch error.code {
        case "invalid_credentials": return .wrongCredentials
        case "rate_limited":
            return .tooManyTries(retryAfterSeconds: error.retryAfter.map { Int($0) })
        case "email_not_verified": return .addressNotProven
        case "transaction_expired": return .tookTooLong
        case "new_password_required": return .ownPasswordNeeded
        case "registration_closed": return .registrationClosed
        case "domain_not_allowed": return .addressDomainNotAllowed
        case "direct_signin_not_allowed": return .signInNotAllowedForApp
        case "invalid_request":
            return .invalidInput(
                field: error.details["field"]?.string.flatMap { fields.contains($0) ? $0 : nil })
        case "invalid_grant", "invalid_token", "missing_credentials": return .notSignedIn
        case "forbidden":
            return error.details["reason"]?.string == "sign_in_again" ? .signInAgain : .notAllowed
        case "mail_not_set_up", "queue_unavailable": return .mailNotSent
        case "provider_unavailable": return .providerUnavailable
        default: break
        }
        // Every release of the server has every route of the account. So a 404 is about the client id or
        // the address, not about the person.
        if error.status == 404 { return .appUnknown }
        if error.status == 429 {
            return .tooManyTries(retryAfterSeconds: error.retryAfter.map { Int($0) })
        }
        if error.status >= 500 { return .serverUnavailable }
        switch error.reason {
        case .notConnected, .timeout, .incomplete, .endUnknown: return .unreachable
        default: return .unexpected
        }
    }
}
