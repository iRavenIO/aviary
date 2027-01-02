import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// What the page of a cluster run says above its tabs: the run waits for this Mac, the cluster does
/// not answer, files wait for a choice. A run on this Mac has none of it.
struct RunPlaceNotices: View {
    let run: RunSummary
    let folder: RunFolderModel
    @State private var choosing = false
    @State private var undoing = false

    var body: some View {
        let notices = RunPlaceText.notices(run)
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ForEach(notices) { card($0) }
                if let text = folder.errorText { NoteLine(text: text, kind: .warning) }
                if let text = folder.resultText { ResultLine(text: text, tone: .success) }
            }
            .sheet(isPresented: $choosing) {
                RunFolderChoice(
                    state: run.place?.folder ?? RunFolderState(path: ""), model: folder,
                    onClose: { choosing = false })
            }
            .alert("Put your folder back?", isPresented: $undoing) {
                Button("Put back", role: .destructive) { Task { await folder.undo() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "What the run changed in your folder is taken back. What you changed after it stays."
                )
            }
        }
    }

    private func card(_ notice: RunPlaceNotice) -> some View {
        NoticeCard(
            title: notice.title, message: notice.message, symbol: symbol(notice.kind),
            tone: tone(notice.kind)
        ) {
            if folder.isOffered {
                switch notice.kind {
                case .folder:
                    Button("Choose\u{2026}") { choosing = true }.buttonStyle(.primaryPill)
                case .undo:
                    Button("Put back\u{2026}") { undoing = true }
                        .buttonStyle(.secondaryPill).disabled(folder.isBusy)
                default: EmptyView()
                }
            }
        }
    }

    private func symbol(_ kind: RunPlaceNotice.Kind) -> String {
        switch kind {
        case .standby: "moon.zzz"
        case .away, .line, .terminal: "wifi.exclamationmark"
        case .log: Tokens.Icons.State.warning.symbol
        case .folder, .undo: "folder"
        case .changes: "arrow.down.circle"
        }
    }

    private func tone(_ kind: RunPlaceNotice.Kind) -> Color {
        switch kind {
        case .log: Color.av.errorWord
        case .standby, .away, .line, .terminal, .folder: Color.av.degraded
        case .undo, .changes: Color.av.textSecondary
        }
    }
}

/// The files of a live folder that wait: each side keeps its own version until the person takes one.
struct RunFolderChoice: View {
    let state: RunFolderState
    let model: RunFolderModel
    let onClose: () -> Void

    static let width: CGFloat = 560
    private static let listHeight: CGFloat = 360

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            Text("Files that wait")
                .avStyle("dialogTitle")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            AvScroll {
                VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                    part(
                        "Changed on both sides, or able to start a program on this Mac",
                        state.conflicts)
                    part("Deleted by the run", state.runDeletes)
                    part("Deleted on this Mac", state.macDeletes)
                    if !state.waits {
                        Text("Nothing waits any more.")
                            .avStyle("body").foregroundStyle(Color.av.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.listHeight)
            if let text = model.errorText { NoteLine(text: text, kind: .warning) }
            HStack {
                Spacer()
                Button("Close", action: onClose)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgPopover)
    }

    @ViewBuilder private func part(_ title: String, _ paths: [String]) -> some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack {
                    Text(title).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if paths.count > 1 { buttons(paths, "All mine", "All of the run") }
                }
                ForEach(paths, id: \.self) { path in
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: EventRows.safe(path, limit: 300))
                            .avStyle("mono")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1).truncationMode(.middle)
                            .help(EventRows.safe(path, limit: 300))
                        Spacer(minLength: Tokens.Spacing.s)
                        buttons([path], "Mine", "The run's")
                    }
                }
            }
        }
    }

    private func buttons(_ paths: [String], _ mine: String, _ theirs: String) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            Button(mine) { Task { await model.take(.takeMac, paths) } }
            Button(theirs) { Task { await model.take(.takeRun, paths) } }
        }
        .buttonStyle(.secondaryPill)
        .disabled(model.isBusy)
        .fixedSize()
    }
}
