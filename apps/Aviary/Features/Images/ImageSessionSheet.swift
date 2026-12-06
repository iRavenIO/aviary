import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The golden image session (premium plan E6b): a root shell in the session VM with the same
/// terminal view as a run's shell, then "Create Golden Image" with a tag field, or Cancel. A
/// step bar shows where the session is. Found credential files are listed with "Create Anyway"
/// and Cancel; a privilege fault is an error with no "anyway". Closing the sheet cancels a
/// session that made no image. Every text from the daemon is plain text.
struct ImageSessionSheet: View {
    let golden: GoldenImagesModel
    let session: ImageSessionModel
    @State private var clipboardNote = TerminalClipboardNote()

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            header
            ProgressStepsView(
                steps: ImageSessionModel.Step.allCases.map(\.title), current: stepIndex)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer
        }
        .padding(Tokens.Spacing.xl)
        .frame(
            minWidth: ImageSessionMetrics.minimumWidth, idealWidth: ImageSessionMetrics.idealWidth,
            minHeight: ImageSessionMetrics.minimumHeight,
            idealHeight: ImageSessionMetrics.idealHeight
        )
        .background(Color.av.bgWindow)
        .task { await session.start() }
    }

    /// The step bar's current step; past the last when the image was made.
    private var stepIndex: Int {
        if case .done = session.phase { return ImageSessionModel.Step.allCases.count }
        return session.step.rawValue
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Text(session.request.mode == .new ? "New Golden Image" : "Edit Golden Image")
                .avStyle("title")
                .foregroundStyle(Color.av.textPrimary)
            Text(verbatim: "\(session.request.agentId) · \(session.request.projectRoot)")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.request.projectRoot)
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .starting:
            LoadingStateView(sentence: "Starting the session VM with a copy of the project.")
        case .ready:
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(
                    "A root shell in the session. Install what the agent needs. The project copy "
                        + "is never part of the image."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                terminal
            }
        case .sealing:
            LoadingStateView(
                sentence: "Checking and sealing the golden image. This can take a few minutes.")
        case .foundFiles(let files):
            foundFiles(files)
        case .done(let version, _):
            ResultLine(
                text: version.isEmpty
                    ? "Created the golden image." : "Created the golden image \(version).",
                tone: .success)
        case .privilegeFault(let text), .failed(let text):
            ResultLine(text: text, tone: .failure)
        case .cancelled:
            ResultLine(text: "The session was cancelled. No golden image was made.", tone: .neutral)
        }
    }

    @ViewBuilder private var terminal: some View {
        if let id = session.shellId,
            let shell = session.shells.shells(of: session.shellKey).first(where: { $0.id == id })
        {
            switch shell.state {
            case .failed(let text):
                ResultLine(text: text, tone: .failure)
            case .ended:
                Text(RunShells.endedLine)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            case .opening, .open:
                ShellTerminalScreen(shells: session.shells, shellId: id, note: clipboardNote)
                    .background(
                        Color.av.bgRaised.opacity(TerminalLook.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    )
                    .accessibilityLabel("Root shell of the golden image session")
            }
        }
    }

    private func foundFiles(_ files: [String]) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("The image holds files that may contain credentials:")
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            ScrollView {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                        Text(verbatim: file)
                            .avStyle("mono")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(file)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(
                "Anyone who runs this image can read them. Create it anyway only if they hold "
                    + "no secret."
            )
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var footer: some View {
        @Bindable var session = session
        HStack(spacing: Tokens.Spacing.s) {
            if let error = session.tagError {
                Text(error)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .lineLimit(2)
                    .layoutPriority(-1)
            }
            Spacer(minLength: Tokens.Spacing.s)
            switch session.phase {
            case .ready:
                if session.tagEditable {
                    TextField("Tag (optional)", text: $session.tagDraft)
                        .aviaryField()
                        .frame(width: GoldenImageMetrics.tagFieldWidth)
                } else if !session.tagDraft.isEmpty {
                    Text(verbatim: "Tag \(session.tagDraft)")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(session.tagDraft)
                }
                cancelButton
                Button("Create Golden Image") { Task { await session.create() } }
                    .buttonStyle(.primaryPill)
            case .foundFiles:
                cancelButton
                Button("Create Anyway") { Task { await session.createAnyway() } }
                    .buttonStyle(.destructivePill)
            case .starting, .sealing:
                cancelButton.disabled(session.phase == .sealing)
            case .done, .privilegeFault, .failed, .cancelled:
                Button("Close") { close() }
                    .buttonStyle(.primaryPill)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// Cancel is the default button: Return never creates by accident.
    private var cancelButton: some View {
        Button("Cancel") { close() }
            .buttonStyle(.secondaryPill)
            .keyboardShortcut(.cancelAction)
    }

    private func close() { Task { await golden.closeSession() } }
}

/// The sheet's size: room for an 80 column terminal, and no more than the window's minimum.
enum ImageSessionMetrics {
    static let minimumWidth = Tokens.Window.minimumWidth - Tokens.Sidebar.width
    static let idealWidth = Tokens.Window.minimumWidth - Tokens.Spacing.xl * 4
    static let minimumHeight = Tokens.Window.minimumHeight - Tokens.Spacing.xl * 6
    static let idealHeight = Tokens.Window.minimumHeight - Tokens.Spacing.xl * 2
}
