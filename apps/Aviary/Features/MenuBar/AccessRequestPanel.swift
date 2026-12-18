import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The content of the request panel under the menu bar icon (shared folder plan, W7): the run,
/// what is asked, the agent's reason and one button per answer the kind allows. The reason is
/// plain text, never Markdown or a link.
struct AccessRequestPanel: View {
    let request: AccessRequest
    /// The run of the request from the app's run list; nil shows "unknown".
    let run: RunSummary?
    /// "1 of 3" when more wait.
    let countText: String?
    let onAnswer: (AccessAnswer) -> Void

    static let width: CGFloat = 420
    static let reasonLines = 4

    /// The answers shown, in the order of the kind.
    static func answers(_ request: AccessRequest) -> [AccessAnswer] { request.answers }

    static func reasonText(_ request: AccessRequest) -> String {
        guard let reason = request.reason, !reason.isEmpty else { return "No reason given." }
        return reason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: AccessRequestPanelText.runName(run, runId: request.runId))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Tokens.Spacing.s)
                if let countText {
                    Text(verbatim: countText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            if AccessRequestPanelText.isDesktopFolder(request) {
                // Desktop SSH plan, 9.4: one sentence, the folder shown whole.
                Text(verbatim: AccessRequestPanelText.desktopFolderLine(request))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: AccessRequestPanelText.desktopFolderNote)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                line("Agent", AccessRequestPanelText.agentName(run))
                line("Project", AccessRequestPanelText.projectPath(run), mono: true)
                line("Asks for", AccessRequestPanelText.kindWords(request.kind))
                line("Target", AccessRequestPanelText.target(request), mono: true, lines: 3)
            }
            if request.kind != .root, !AccessRequestPanelText.isDesktopFolder(request) {
                Text(verbatim: Self.reasonText(request))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(Self.reasonLines)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Tokens.Spacing.s) {
                ForEach(Self.answers(request), id: \.self) { answer in
                    let button = Button(AccessRequestPanelText.answerTitle(answer, for: request)) {
                        onAnswer(answer)
                    }
                    if answer == .session {
                        button.buttonStyle(.primaryPill(busy: false))
                    } else {
                        button.buttonStyle(.secondaryPill)
                    }
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
        .padding(Tokens.Spacing.m)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgWindow)
    }

    private func line(_ label: String, _ value: String, mono: Bool = false, lines: Int = 1)
        -> some View
    {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            Text(verbatim: label + ":")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            Text(verbatim: value)
                .font(Font.av(Tokens.textStyle(mono ? "mono" : "body")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(lines)
                .truncationMode(.middle)
        }
    }
}

/// The panel's root view: it reads the model, so it follows the queue without being rebuilt.
struct AccessRequestPanelRoot: View {
    let model: AppModel

    var body: some View {
        if let request = model.access.current {
            AccessRequestPanel(
                request: request, run: model.runs.first { $0.id == request.runId },
                countText: model.access.countText,
                onAnswer: { answer in Task { await model.access.answer(answer) } }
            )
            .id(request.id)
        }
    }
}
