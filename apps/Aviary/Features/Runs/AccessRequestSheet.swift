import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The dialog of one access request. The target and the reason come from
/// outside: `AccessOutsideText` shows them as plain text in a place of their own.
struct AccessRequestSheet: View {
    let request: AccessRequest
    /// The run's name and project, for example "Claude Code run in aviary".
    let runTitle: String
    /// "1 of 3" when more wait.
    let countText: String?
    let onAnswer: (AccessAnswer) -> Void

    static let width: CGFloat = 660
    /// The most height of the target and of the reason. The longest that the daemon lets through
    /// (a host of 253 characters, 500 bytes of a command or a reason) is whole in it.
    static let targetHeight = 200.0
    static let reasonHeight = 144.0

    @Environment(\.dialogWords) private var words
    @State private var gate = ReadingGate()

    /// The label before the target, by the kind of the request.
    static func targetLabel(_ request: AccessRequest) -> String {
        switch request.kind {
        case .host: return "Host"
        case .port: return "Port"
        case .folder: return "Folder"
        case .root: return "Command"
        case .ssh, .key: return "Key"
        // The daemon refuses this kind (it cannot reach the dialog).
        case .path: return "Protected path"
        }
    }

    /// The target as shown, with the port when the request names one. For root it is the
    /// command the guest rendered from the agent's list of words, shell-quoted, which is exactly
    /// what "Allow once" allows. A cut command ends with "(cut)".
    static func targetText(_ request: AccessRequest) -> String {
        AccessRequestPanelText.target(request)
    }

    static func sourceText(_ request: AccessRequest) -> String {
        switch request.source {
        case .gateway: return "Asked by: the network gateway saw this request"
        case .agent: return "Asked by: the agent"
        }
    }

    static func title(_ request: AccessRequest) -> String {
        if request.kind == .ssh { return AccessRequestPanelText.sshTitle }
        if request.kind == .key { return AccessRequestPanelText.keyTitle }
        return request.kind == .root ? "The agent asks for root" : "The agent asks for access"
    }

    static func help(_ request: AccessRequest) -> String {
        AccessRequestPanelText.help(request) ?? buttonHelp(request)
    }

    /// One answer button: its title, whether it is the filled one, the key that presses it and
    /// whether it can be pressed.
    struct ButtonItem: Equatable {
        enum Key { case none, returnKey, escape }
        let answer: AccessAnswer
        let title: String
        let primary: Bool
        let key: Key
        let enabled: Bool
        /// The tooltip; only the buttons of an ssh request have one.
        var help: String?
    }

    /// The buttons in order, Deny first. Escape is always Deny. "Allow once" is the main button and
    /// the only one that Return may press (`AccessRequestPanelText.mainAnswer`): the two wider
    /// answers never have a key. For root no button has Return: a Return
    /// typed for another window must never give root, so the person has to click. The SSH key is
    /// the same.
    static func buttons(_ request: AccessRequest) -> [ButtonItem] {
        let clickOnly = AccessRequestPanelText.isClickOnly(request)
        let main = AccessRequestPanelText.mainAnswer(request)
        var items = [
            ButtonItem(answer: .deny, title: "Deny", primary: false, key: .escape, enabled: true)
        ]
        // An answer the policy leaves out is not offered,
        // not shown greyed out.
        if request.answers.contains(.once) {
            items.append(
                ButtonItem(
                    answer: .once, title: clickOnly ? "Allow once" : "Allow once (10 minutes)",
                    primary: main == .once, key: main == .once ? .returnKey : .none, enabled: true,
                    help: AccessRequestPanelText.answerHelp(.once, for: request)))
        }
        if request.answers.contains(.session) {
            items.append(
                ButtonItem(
                    answer: .session, title: "Allow for this session", primary: false, key: .none,
                    enabled: true,
                    help: AccessRequestPanelText.answerHelp(.session, for: request)))
        }
        // Root is about the VM only, so it has no project answer.
        if request.answers.contains(.project) {
            items.append(
                ButtonItem(
                    answer: .project, title: "Always for this project", primary: false, key: .none,
                    enabled: true, help: AccessRequestPanelText.answerHelp(.project, for: request)))
        }
        // A key is asked for again and again, so the answer for the whole run comes first.
        if request.kind == .key {
            items.sort { a, b in
                (request.answers.firstIndex(of: a.answer) ?? 0)
                    < (request.answers.firstIndex(of: b.answer) ?? 0)
            }
        }
        return items
    }

    @ViewBuilder private func answerButton(_ item: ButtonItem) -> some View {
        let button = GuardedAnswerButton(
            title: words(item.title), allows: item.answer != .deny, main: item.primary, gate: gate
        ) { onAnswer(item.answer) }
        .disabled(!item.enabled)
        .help(item.help ?? "")
        switch item.key {
        case .returnKey: button.keyboardShortcut(.defaultAction)
        case .escape: button.keyboardShortcut(.cancelAction)
        case .none: button
        }
    }

    /// What each answer that is offered gives; one that is left out is not named.
    static func buttonHelp(_ request: AccessRequest) -> String {
        let sentences: [(AccessAnswer, String)] = [
            (.once, "Allow once opens it for 10 minutes."),
            (.session, "Allow for this session opens it until the run ends."),
            (.project, "Always for this project adds a rule to the project."),
            (.deny, "Deny keeps it closed."),
        ]
        return sentences.filter { request.answers.contains($0.0) }.map(\.1)
            .joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            head
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                facts
                if !AccessRequestPanelText.isClickOnly(request) {
                    AccessReason(request: request, most: Self.reasonHeight)
                }
                if let warning = AccessRequestPanelText.warning(request) {
                    AccessWarning(text: warning)
                }
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                Text(verbatim: words(Self.help(request)))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                AccessAnswers {
                    ForEach(Self.buttons(request), id: \.answer) { answerButton($0) }
                }
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgPopover)
        .reads(gate, needsKey: true)
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: words(Self.title(request)))
                    .avStyle("dialogTitle")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Tokens.Spacing.s)
                if let countText {
                    Text(verbatim: countText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
            }
            Text(verbatim: AccessRequestPanelText.visible(runTitle))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What is asked for and who asks. All values come from outside; only a key's comment is cut,
    /// at its end.
    private var facts: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Grid(
                alignment: .leading, horizontalSpacing: Tokens.Spacing.m,
                verticalSpacing: Tokens.Spacing.s
            ) {
                if let rows = AccessRequestPanelText.keyFacts(request) {
                    ForEach(rows) { row in
                        AccessFact(
                            label: row.label, value: row.value, lines: row.mayBeCut ? 2 : nil,
                            most: Self.targetHeight)
                    }
                } else {
                    AccessFact(
                        label: Self.targetLabel(request), value: Self.targetText(request),
                        most: Self.targetHeight)
                }
            }
            Text(verbatim: words(Self.sourceText(request)))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
