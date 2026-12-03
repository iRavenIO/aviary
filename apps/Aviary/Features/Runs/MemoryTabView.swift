import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Memory tab: the writes to the agent's memory in time order, each with its diff. The diff
/// is the one the Changes tab draws. All text is plain text (ruling E11).
struct MemoryTabView: View {
    let model: MemoryTabModel
    let events: [Event]
    let range: TraceTimeRange?
    let timeZone: TimeZone
    let onShowAll: () -> Void
    /// The daemon's file history; with a client, each memory file has a "History" control.
    var history: (any FileHistoryClient)?
    let runId: String
    @State private var historyModel: FileHistoryModel?

    init(
        model: MemoryTabModel, events: [Event], range: TraceTimeRange?,
        timeZone: TimeZone = .current, history: (any FileHistoryClient)? = nil,
        runId: String = "", onShowAll: @escaping () -> Void
    ) {
        self.history = history
        self.runId = runId
        self.model = model
        self.events = events
        self.range = range
        self.timeZone = timeZone
        self.onShowAll = onShowAll
    }

    var body: some View {
        let entries = model.entries(events: events, range: range)
        if let historyModel {
            FileHistoryView(
                model: historyModel, events: events, timeZone: timeZone,
                onClose: { self.historyModel = nil }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            list(entries)
        }
    }

    private func list(_ entries: [MemoryEntry]) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            TraceRangeLine(range: range, onShowAll: onShowAll)
            Text(MemoryTabText.caption)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if entries.isEmpty {
                Text(range == nil ? MemoryTabText.empty : MemoryTabText.emptyInRange)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AvScroll {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                        ForEach(entries) { entry in entryView(entry) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: entries.map(\.id)) { await model.load(entries) }
    }

    private func entryView(_ entry: MemoryEntry) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: EventRows.time(entry.write.ts, timeZone: timeZone))
                    .font(Font.av(Tokens.textStyle("mono")))
                    .foregroundStyle(Color.av.textSecondary)
                Text(verbatim: entry.write.tool)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Text(verbatim: entry.write.path)
                    .font(Font.av(Tokens.textStyle("mono")))
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if history != nil {
                    Button(FileHistoryText.button) {
                        historyModel = FileHistoryModel(
                            runId: runId, path: entry.write.path, client: history)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.av.accent)
                }
            }
            if let diff = entry.diff {
                DiffFileView(
                    header: DiffFileHeader(
                        path: entry.write.path, badge: .changed, oldPath: nil),
                    diff: diff
                )
                .frame(maxWidth: .infinity, minHeight: 80, maxHeight: 260)
                .background(
                    Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
            } else if let note = entry.note {
                Text(verbatim: note)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
    }
}
