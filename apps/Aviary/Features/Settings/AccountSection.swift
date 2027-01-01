import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// Settings, Account (ADR 0015): the server in force, the account at it and the policy.
struct AccountSection: View {
    let model: AccountModel
    @Environment(\.closedKeys) private var closed
    @Environment(\.openURL) private var openURL

    private enum Form { case signIn, register, forgot }

    @State private var form = Form.signIn
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var changing = false
    @State private var address = ""
    @State private var clientID = ""

    var body: some View {
        SectionCard("Account") {
            stack {
                note(AccountText.about(required: model.reply?.signInRequired == true))
                if model.serverChanged { note(AccountText.changed, tone: Color.av.textPrimary) }
                state
                if let text = model.errorText { ResultLine(text: text, tone: .failure) }
                if let text = model.note { note(text, tone: Color.av.textPrimary) }
            }
        }
        if let server = model.server { serverCard(server) }
        if let reply = model.reply { policyCard(reply) }
    }

    private func stack<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String, tone: Color = Color.av.textSecondary) -> some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ title: String, primary: Bool = false, _ action: @escaping () -> Void)
        -> some View
    {
        Group {
            if primary {
                Button(title, action: action).buttonStyle(.primaryPill)
            } else {
                Button(title, action: action).buttonStyle(.secondaryPill)
            }
        }
    }

    private var emailField: some View {
        TextField("Email address", text: $email).textContentType(.username).aviaryField()
    }

    private var passwordField: some View {
        SecureField("Password", text: $password).textContentType(.password).aviaryField()
    }

    /// The password and the code are not kept after they were sent.
    private func run(_ action: @escaping @MainActor (String) async -> Void, with secret: String) {
        password = ""
        code = ""
        Task { await action(secret) }
    }

    @ViewBuilder private var state: some View {
        switch model.phase {
        case .loading: note("Reading the server\u{2026}")
        case .unavailable(let why):
            note(why, tone: Color.av.textPrimary)
            button("Try again") { Task { await model.load() } }
        case .serverNotReady:
            note(AccountText.notReady, tone: Color.av.textPrimary)
            invitation
        case .noUsableSignIn:
            note(AccountText.noUsableSignIn, tone: Color.av.textPrimary)
            invitation
            button("Try again") { Task { await model.load() } }
        case .signedOut: signedOut
        case .signingIn: note("Signing in\u{2026}", tone: Color.av.textPrimary)
        case .secondFactor:
            note("Enter the code of your authenticator app.", tone: Color.av.textPrimary)
            TextField("Code", text: $code).textContentType(.oneTimeCode).aviaryField()
            HStack(spacing: Tokens.Spacing.s) {
                button("Continue", primary: true) { run(model.secondFactor, with: code) }
                button("Cancel") { Task { await model.cancelSignIn() } }
            }
        case .proofNeeded:
            note(AccountText.proof, tone: Color.av.textPrimary)
            HStack(spacing: Tokens.Spacing.s) {
                button("Continue", primary: true) { Task { await model.checkProof() } }
                button("Send the mail again") { Task { await model.resendProof() } }
                button("Cancel") { Task { await model.cancelSignIn() } }
            }
        case .signedIn(let name): signedIn(name)
        }
    }

    /// The same offer as the step of Setup.
    @ViewBuilder private var invitation: some View {
        let invite = model.invite
        if !invite.canSignIn, invite.page != nil { note(AccountInvite.signInLater) }
        if let page = invite.page {
            button(invite.buttonTitle) { openURL(page) }
        }
    }

    @ViewBuilder private var signedOut: some View {
        note("Signed out.", tone: Color.av.textPrimary)
        invitation
        if model.methods.contains(.password) {
            switch model.registration != .open && form == .register ? .signIn : form {
            case .signIn:
                emailField
                passwordField
                HStack(spacing: Tokens.Spacing.s) {
                    button("Sign in", primary: true) {
                        let address = email
                        run({ await model.signIn(email: address, password: $0) }, with: password)
                    }
                    if model.registration == .open {
                        button("Create account") { form = .register }
                    }
                    button("Forgot password") { form = .forgot }
                }
                if let why = AccountText.registration(model.registration) { note(why) }
            case .register:
                emailField
                passwordField
                note("A password has 10 to 256 characters. A link in a mail proves your address.")
                HStack(spacing: Tokens.Spacing.s) {
                    button("Create account", primary: true) {
                        let address = email
                        run({ await model.register(email: address, password: $0) }, with: password)
                    }
                    button("Back") { form = .signIn }
                }
            case .forgot:
                emailField
                HStack(spacing: Tokens.Spacing.s) {
                    button("Send the link", primary: true) {
                        Task { await model.forgotPassword(email: email) }
                    }
                    button("Back") { form = .signIn }
                }
            }
        }
        if model.methods.contains(.apple) {
            Button {
                Task { await model.signInThroughWeb() }
            } label: {
                // Apple's mark and words, as its rules for this button ask.
                Label(AccountMethod.apple.title, systemImage: "apple.logo")
            }
            .buttonStyle(.secondaryPill)
        }
    }

    @ViewBuilder private func signedIn(_ name: String) -> some View {
        note(name.isEmpty ? "Signed in." : "Signed in as \(name).", tone: Color.av.textPrimary)
        if let problem = model.policyProblem {
            note(problem, tone: Color.av.degraded)
        }
        if model.confirmingDelete {
            note(AccountText.deleteWarning, tone: Color.av.textPrimary)
            SecureField(
                "Password, needed when you signed in more than ten minutes ago",
                text: Binding(get: { model.typedPassword }, set: { model.typedPassword = $0 })
            )
            .aviaryField()
            HStack(spacing: Tokens.Spacing.s) {
                Button("Delete my account", role: .destructive) {
                    let secret = model.typedPassword
                    model.confirmingDelete = false
                    model.typedPassword = ""
                    run({ await model.deleteAccount(password: $0) }, with: secret)
                }
                .buttonStyle(.secondaryPill)
                button("Cancel") {
                    model.confirmingDelete = false
                    model.typedPassword = ""
                }
            }
        } else {
            HStack(spacing: Tokens.Spacing.s) {
                button("Sign out") { Task { await model.signOut() } }
                button("Delete account\u{2026}") { model.confirmingDelete = true }
            }
        }
    }

    private func serverCard(_ server: AccountServerInfo) -> some View {
        SectionCard("Server") {
            stack {
                ForEach(model.reply?.notices ?? [], id: \.self) { notice in
                    note(AccountText.notice(notice), tone: Color.av.textPrimary)
                }
                if server.isManaged {
                    ClosedValue(server.address, note: AccountText.managed)
                } else {
                    ClosedValue(server.address, note: AccountText.source(server.source))
                    if changing {
                        note(AccountText.changeWarning, tone: Color.av.textPrimary)
                        TextField("https address", text: $address).aviaryField()
                        TextField("Client id", text: $clientID).aviaryField()
                        HStack(spacing: Tokens.Spacing.s) {
                            button("Change server", primary: true) {
                                Task {
                                    if await model.changeServer(
                                        address: address, clientID: clientID)
                                    {
                                        changing = false
                                    }
                                }
                            }
                            button("Cancel") { changing = false }
                        }
                    } else {
                        button("Change\u{2026}") {
                            address = server.address
                            clientID = server.clientID ?? ""
                            changing = true
                        }
                    }
                }
            }
        }
    }

    private func policyCard(_ reply: ServerPolicyReply) -> some View {
        SectionCard("Policy") {
            stack {
                ForEach(
                    AccountText.policy(
                        reply, closes: reply.id.map(closed.count(policy:)) ?? 0,
                        asked: model.policyAskedAt
                    ) {
                        Formatting.timestamp($0)
                    }, id: \.self
                ) { line in
                    note(line, tone: Color.av.textPrimary)
                }
                if case .signedIn = model.phase {
                    button("Check now") { Task { await model.refreshPolicy() } }
                }
            }
        }
    }
}
