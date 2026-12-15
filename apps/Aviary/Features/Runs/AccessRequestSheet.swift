import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The dialog of one access request (next version plan, C7). The reason is the agent's text and
/// is shown as plain text only: never as Markdown, never as a link.
struct AccessRequestSheet: View {
    let request: AccessRequest
    /// The run's name and project, for example "Claude Code run in aviary".
    let runTitle: String
    /// "1 of 3" when more wait.
    let countText: String?
    let onAnswer: (AccessAnswer) -> Void

    static let width: CGFloat = 660

    /// The label before the target, by the kind of the request.
    static func targetLabel(_ request: AccessRequest) -> String {
        switch request.kind {
        case .host: return "Host"
        case .port: return "Port"
        case .folder: return "Folder"
        case .root: return "Command"
        // The daemon refuses this kind until stage S is built (it cannot reach the dialog).
        case .ssh: return "SSH key"
        // The daemon refuses this kind until task W4 is built (it cannot reach the dialog).
        case .path: return "Protected path"
        }
    }

    /// The target as shown, with the port when the request names one. For root it is the
    /// command the guest rendered from the agent's list of words, shell-quoted, which is exactly
    /// what "Allow once" allows (stage R review, B1). A cut command ends with "(cut)".
    static func targetText(_ request: AccessRequest) -> String {
        if request.kind == .root { return request.reason ?? "" }
        guard let port = request.port else { return request.target }
        return "\(request.target):\(port)"
    }

    static func sourceText(_ request: AccessRequest) -> String {
        switch request.source {
        case .gateway: return "Asked by: the network gateway saw this request"
        case .agent: return "Asked by: the agent"
        }
    }

    static func title(_ request: AccessRequest) -> String {
        request.kind == .root ? "The agent asks for root" : "The agent asks for access"
    }

    static func help(_ request: AccessRequest) -> String {
        guard request.kind == .root else { return buttonHelp }
        return request.reasonIsCut ? rootCutHelp + " " + rootHelp : rootHelp
    }

    /// Stage R review, B1 and S3, and re-review R-S1: what each answer really gives.
    static let rootHelp =
        "Allow once lets the agent run exactly this command as root, one time. A command run as "
        + "root can change anything in the VM, so even once can't be taken back. "
        + "Allow for this session gives full root until the run ends, including the power to "
        + "change the agent's own settings in the VM. The network stays controlled on the Mac."

    /// Re-review R-S1: shown when the guest found that the command runs a shell or interpreter,
    /// or names a path the agent can change.
    static let fullRootWarning =
        "This command runs a file the agent can change, so allowing it gives the agent full root."

    /// The warning line for a request, or nil when it has none.
    static func warning(_ request: AccessRequest) -> String? {
        request.givesFullRoot ? fullRootWarning : nil
    }

    static let rootCutHelp = "The command is too long to show whole, so it can't be allowed once."

    /// One answer button: its title, whether it is the filled one, the key that presses it and
    /// whether it can be pressed.
    struct ButtonItem: Equatable {
        enum Key { case none, returnKey, escape }
        let answer: AccessAnswer
        let title: String
        let primary: Bool
        let key: Key
        let enabled: Bool
    }

    /// The buttons in order. Escape is always Deny. Return is "Allow for this session" for the
    /// network. For root no button has Return (stage R re-review, R-S2): a Return typed for
    /// another window must never give root, so the person has to click.
    static func buttons(_ request: AccessRequest) -> [ButtonItem] {
        let root = request.kind == .root
        var items = [
            ButtonItem(answer: .deny, title: "Deny", primary: false, key: .escape, enabled: true)
        ]
        items.append(
            ButtonItem(
                answer: .once, title: root ? "Allow once" : "Allow once (10 minutes)",
                primary: false, key: .none,
                enabled: request.answers.contains(.once)))
        items.append(
            ButtonItem(
                answer: .session, title: "Allow for this session", primary: !root,
                key: root ? .none : .returnKey, enabled: true))
        // Stage R: root is about the VM only, so it has no project answer.
        if request.answers.contains(.project) {
            items.append(
                ButtonItem(
                    answer: .project, title: "Always for this project", primary: false, key: .none,
                    enabled: true))
        }
        return items
    }

    @ViewBuilder private func answerButton(_ item: ButtonItem) -> some View {
        let button = Button(item.title) { onAnswer(item.answer) }.disabled(!item.enabled)
        switch (item.primary, item.key) {
        case (true, .returnKey):
            button.buttonStyle(.primaryPill(busy: false)).keyboardShortcut(.defaultAction)
        case (true, _):
            button.buttonStyle(.primaryPill(busy: false))
        case (false, .returnKey):
            button.buttonStyle(.secondaryPill).keyboardShortcut(.defaultAction)
        case (false, .escape):
            button.buttonStyle(.secondaryPill).keyboardShortcut(.cancelAction)
        case (false, _):
            button.buttonStyle(.secondaryPill)
        }
    }

    static let buttonHelp =
        "Allow once opens it for 10 minutes. Allow for this session opens it until the run ends. "
        + "Always for this project adds a rule to the project. Deny keeps it closed."

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: Self.title(request))
                    .avStyle("title")
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Tokens.Spacing.s)
                if let countText {
                    Text(verbatim: countText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            Text(verbatim: runTitle)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            (Text(verbatim: Self.targetLabel(request) + ": ")
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                + Text(verbatim: Self.targetText(request))
                .font(Font.av(Tokens.textStyle("mono"))))
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(verbatim: Self.sourceText(request))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
            if request.kind != .root { reason }
            if let warning = Self.warning(request) {
                Label {
                    Text(verbatim: warning)
                        .avStyle("bodyStrong")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(Color.av.errorWord)
                .accessibilityElement(children: .combine)
            }
            Text(verbatim: Self.help(request))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Tokens.Spacing.s) {
                ForEach(Self.buttons(request), id: \.answer) { item in
                    answerButton(item)
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .padding(Tokens.Spacing.l)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgWindow)
    }

    @ViewBuilder private var reason: some View {
        if let text = request.reason, !text.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text("The agent says:").avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                // `verbatim` keeps the text out of Markdown and link detection.
                Text(verbatim: text)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("No reason given.").avStyle("body").foregroundStyle(Color.av.textSecondary)
        }
    }
}
