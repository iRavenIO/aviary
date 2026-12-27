import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The content of the request panel under the menu bar icon: the run,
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
    /// The most height of the target and of the reason. The longest host and the longest root
    /// command are whole in it, since "Once" allows exactly what stands there.
    static let targetHeight = 200.0
    static let reasonHeight = 80.0

    @Environment(\.dialogWords) private var words
    @State private var gate = ReadingGate()

    /// The answers shown, in the order of the kind.
    static func answers(_ request: AccessRequest) -> [AccessAnswer] { request.answers }

    /// The filled answer, the same as in the sheet: "once" or none. No button of the panel has a
    /// key, as the panel never takes the keyboard.
    static func isMain(_ answer: AccessAnswer, _ request: AccessRequest) -> Bool {
        AccessRequestPanelText.mainAnswer(request) == answer
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.dialog, style: .continuous)
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(
                    verbatim: AccessRequestPanelText.visible(
                        AccessRequestPanelText.runName(run, runId: request.runId))
                )
                .avStyle("cardTitle")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                Spacer(minLength: Tokens.Spacing.s)
                if let countText {
                    Text(verbatim: countText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if AccessRequestPanelText.isDesktopFolder(request) {
                    // One sentence, the folder shown whole.
                    AccessOutsideText(
                        text: AccessRequestPanelText.desktopFolderLine(request), style: "body",
                        most: Self.targetHeight)
                    note(AccessRequestPanelText.desktopFolderNote)
                } else {
                    facts
                    if let warning = AccessRequestPanelText.warning(request) {
                        AccessWarning(text: warning)
                    }
                    if let help = AccessRequestPanelText.help(request) {
                        note(help)
                    } else {
                        AccessReason(request: request, most: Self.reasonHeight)
                    }
                }
            }
            AccessAnswers {
                ForEach(Self.answers(request), id: \.self) { answer in
                    GuardedAnswerButton(
                        title: words(AccessRequestPanelText.answerTitle(answer, for: request)),
                        allows: answer != .deny, main: Self.isMain(answer, request), gate: gate
                    ) { onAnswer(answer) }
                    .help(
                        request.kind == .ssh
                            ? AccessRequestPanelText.sshAnswerHelp(answer) ?? "" : "")
                }
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(width: Self.width, alignment: .leading)
        .background(shape.fill(Color.av.bgPopover))
        .overlay(shape.strokeBorder(Color.av.separator, lineWidth: 1))
        .reads(gate, needsKey: false)
    }

    /// Who asks, for which project and for what. All values but the kind come from outside.
    private var facts: some View {
        Grid(
            alignment: .leading, horizontalSpacing: Tokens.Spacing.m,
            verticalSpacing: Tokens.Spacing.s
        ) {
            fact("Agent", AccessRequestPanelText.agentName(run), style: "body")
            fact("Project", AccessRequestPanelText.projectPath(run))
            fact("Asks for", words(AccessRequestPanelText.kindWords(request.kind)), style: "body")
            if request.kind == .ssh {
                // The key, the server and what a signing gives.
                ForEach(AccessRequestPanelText.sshRows(request)) { row in
                    fact(row.label, row.value, lines: row.mayBeCut ? 2 : nil)
                }
            } else {
                fact("Target", AccessRequestPanelText.target(request))
            }
        }
    }

    private func fact(_ label: String, _ value: String, style: String = "mono", lines: Int? = nil)
        -> some View
    {
        AccessFact(
            label: label, value: AccessRequestPanelText.visible(value), style: style, lines: lines,
            most: Self.targetHeight)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: words(text))
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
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
                onAnswer: { answer in
                    Task { await model.access.answer(answer, id: request.id) }
                }
            )
            .id(request.id)
        }
    }
}
