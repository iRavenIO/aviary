import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The history of one file: a list in time order (time, what happened, the tool call), each row
/// opens to the diff of that version in the diff view of the Changes tab (ruling E66). All text
/// is plain text (ruling E11).
struct FileHistoryView: View {
    let model: FileHistoryModel
    let events: [Event]
    let timeZone: TimeZone
    let onClose: () -> Void

    init(
        model: FileHistoryModel, events: [Event], timeZone: TimeZone = .current,
        onClose: @escaping () -> Void
    ) {
        self.model = model
        self.events = events
        self.timeZone = timeZone
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Button(action: onClose) { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(.secondaryPill)
                Text(verbatim: model.path)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            if let failure = model.failure, model.rows.isEmpty {
                ResultLine(text: failure, tone: .failure)
            } else if !model.isLoaded {
                LoadingStateView(sentence: FileHistoryText.loading)
            } else if model.rows.isEmpty {
                EmptyStateView(
                    symbol: "clock.arrow.circlepath", tint: .violet, title: "History",
                    message: FileHistoryText.empty)
            } else {
                if model.truncated { note(FileHistoryText.truncated) }
                AvScroll {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        ForEach(model.rows) { row in rowView(row) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: events.count) { await model.load(events: events) }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowView(_ row: FileHistoryRow) -> some View {
        let open = model.expanded.contains(row.id)
        return VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Button {
                Task { await model.toggle(row) }
            } label: {
                HStack(spacing: Tokens.Spacing.s) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .foregroundStyle(Color.av.textTertiary)
                    Text(verbatim: EventRows.time(row.ts, timeZone: timeZone))
                        .font(Font.av(Tokens.textStyle("mono")))
                        .foregroundStyle(Color.av.textSecondary)
                    Text(verbatim: FileHistoryText.op(row.op))
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                    Text(verbatim: row.tool ?? FileHistoryText.noTool)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                    Spacer(minLength: 0)
                }
                .rowCardFrame(selected: open)
            }
            .buttonStyle(.plain)
            if open { diff(row) }
        }
    }

    @ViewBuilder private func diff(_ row: FileHistoryRow) -> some View {
        switch model.diffs[row.id] {
        case .ready(let reply):
            DiffFileView(
                header: DiffFileHeader(path: row.path, badge: model.badge(of: row), oldPath: nil),
                diff: reply
            )
            .padding(Tokens.Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 80, maxHeight: 260)
            .diffCard()
        case .note(let text):
            Text(verbatim: text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
        case .loading, nil:
            Text(verbatim: FileHistoryText.loading)
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
        }
    }
}

/// The "History" control: a menu of files that opens the history of the one chosen.
struct FileHistoryMenu: View {
    let paths: [String]
    let onPick: (String) -> Void

    var body: some View {
        Menu(FileHistoryText.button) {
            ForEach(paths, id: \.self) { path in
                Button(path) { onPick(path) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(paths.isEmpty)
    }
}
