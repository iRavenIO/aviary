import Foundation

/// The offer of an account, for Setup and for Settings, Account. It is made from what the app
/// already knows of the server in force; making it asks nothing over the network.
public struct AccountInvite: Equatable, Sendable {
    public static let pageOpened = "Your browser shows the page."
    public static let signInLater =
        "Signing in inside the app comes in a later version. The account you make today stays "
        + "valid."

    /// The title of the Setup step.
    public let title: String
    public let buttonTitle: String
    public let about: String
    /// The account page of the server, always https; nil draws no button.
    public let page: URL?
    public let noPageReason: String?
    /// The server has a client id, so the app can sign in.
    public let canSignIn: Bool
    public let required: Bool

    /// - Parameters:
    ///   - server: the server in force, nil when it cannot be told or is not read yet.
    ///   - problem: why the server in force cannot be used, when there is such a reason.
    ///   - required: the administrator asks for a sign-in before a run.
    public init(server: AccountServerInfo?, problem: String?, required: Bool) {
        // "Free" and "open to everybody" are said of the default server only: another one has
        // its own rules.
        let isDefault = server?.source ?? "default" == "default"
        title = isDefault ? "Create your free account" : "Create your account"
        buttonTitle = isDefault ? "Create a free account" : "Create an account"
        var lines = [
            isDefault
                ? "The account is free and open to everybody."
                : "The server decides who may make an account."
        ]
        if !required { lines.append("Aviary works fully without it.") }
        lines.append("No run and no file goes to the server because of it.")
        about = lines.joined(separator: " ")
        self.required = required
        canSignIn = server?.clientID != nil

        var url: URL?
        var reason: String?
        if let problem {
            reason = problem
        } else if let server {
            if let parsed = URL(string: server.address), parsed.scheme?.lowercased() == "https",
                !(parsed.host() ?? "").isEmpty
            {
                url = parsed.appendingPathComponent("account")
            } else {
                reason = "The server's address is not an https address, so Aviary does not open it."
            }
        } else {
            reason = "The server is not read yet."
        }
        page = url
        noPageReason = reason
    }
}

extension AccountModel {
    public var invite: AccountInvite {
        var problem: String?
        if case .unavailable(let why) = phase { problem = why }
        return AccountInvite(
            server: server, problem: problem, required: reply?.signInRequired == true)
    }

    /// The name of who is signed in; nil when nobody is.
    public var signedInName: String? {
        if case .signedIn(let name) = phase { return name }
        return nil
    }
}
