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
        }
    }

    /// The target as shown, with the port when the request names one.
    static func targetText(_ request: AccessRequest) -> String {
        guard let port = request.port else { return request.target }
        return "\(request.target):\(port)"
    }

    static func sourceText(_ request: AccessRequest) -> String {
        switch request.source {
        case .gateway: return "Asked by: the network gateway saw this request"
        case .agent: return "Asked by: the agent"
        }
    }

    static let buttonHelp =
        "Allow once opens it for 10 minutes. Allow for this session opens it until the run ends. "
        + "Always for this project adds a rule to the project. Deny keeps it closed."

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline) {
                Text("The agent asks for access")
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
            reason
            Text(verbatim: Self.buttonHelp)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Tokens.Spacing.s) {
                Button("Deny") { onAnswer(.deny) }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button("Allow once (10 minutes)") { onAnswer(.once) }
                    .buttonStyle(.secondaryPill)
                Button("Allow for this session") { onAnswer(.session) }
                    .buttonStyle(.primaryPill(busy: false))
                    .keyboardShortcut(.defaultAction)
                Button("Always for this project") { onAnswer(.project) }
                    .buttonStyle(.secondaryPill)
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
