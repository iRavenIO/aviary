import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Memory tab: the writes to the agent's memory in time order, each with its diff. The diff
/// is the one the Changes tab draws. All text is plain text.
struct MemoryTabView: View {
    let model: MemoryTabModel
    let events: [Event]
    let range: TraceTimeRange?
    let timeZone: TimeZone
    let onShowAll: () -> Void
    /// The daemon's file history; with a client, each memory file has a "History" control.
    var history: (any FileHistoryClient)?
    let runId: String
    /// True for a run that ended without ever starting.
    let neverStarted: Bool
    let runActive: Bool
    @State private var historyModel: FileHistoryModel?

    init(
        model: MemoryTabModel, events: [Event], range: TraceTimeRange?,
        timeZone: TimeZone = .current, history: (any FileHistoryClient)? = nil,
        runId: String = "", neverStarted: Bool = false, runActive: Bool = false,
        onShowAll: @escaping () -> Void
    ) {
        self.neverStarted = neverStarted
        self.runActive = runActive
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
        let files = model.files?.files ?? []
        let settled =
            model.files == nil || model.files?.phase == .loaded
            || model.files?.phase == .failed
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            TraceRangeLine(range: range, onShowAll: onShowAll)
            if entries.isEmpty && files.isEmpty {
                if !settled {
                    LoadingStateView(sentence: "Reading the saved memory…", shape: .text(lines: 5))
                } else if let files = model.files, files.phase == .failed {
                    ProblemStateView(
                        .failed, title: "The saved memory could not be read",
                        message: "Reading changes nothing: the files stay as they are.",
                        actionTitle: "Try again", action: { Task { await files.refresh() } }
                    )
                    .fillsPage()
                } else {
                    TabEmptyState(
                        symbol: Tokens.Icons.Thing.memory.symbol, title: "No memory yet",
                        line: emptyLine)
                }
            } else {
                AvScroll {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                        if !files.isEmpty, let files = model.files { savedFiles(files) }
                        if !entries.isEmpty {
                            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                                heading("Written in this run")
                                TabNote(MemoryTabText.caption)
                                ForEach(entries) { entry in entryView(entry) }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: entries.map(\.id)) { await model.load(entries) }
        .task { await model.files?.refresh() }
    }

    private var emptyLine: String {
        if neverStarted { return RunMemoryText.neverStarted }
        if range != nil { return MemoryTabText.emptyInRange }
        return runActive ? RunMemoryText.emptyLive : RunMemoryText.empty
    }

    /// The memory files as they are saved, read only, with where they come from.
    private func savedFiles(_ files: RunMemoryModel) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    heading("Saved memory")
                    if let line = files.sourceLine { TabNote(line) }
                }
                Spacer(minLength: 0)
                if files.isLive {
                    Button("Read again") { Task { await files.refresh() } }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                }
            }
            ForEach(files.files, id: \.path) { file in
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: Formatting.homePath(file.path))
                        .help(file.path)
                        .avStyle("mono")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Text(verbatim: file.text)
                        .avStyle("mono")
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if file.truncated {
                        TabNote(RunMemoryText.cut, symbol: "scissors")
                    }
                }
                .pageCard()
            }
            ForEach(files.reply.notes, id: \.self) { note in
                TabNote(note)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("cardTitle")
            .foregroundStyle(Color.av.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    private func entryView(_ entry: MemoryEntry) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: EventRows.time(entry.write.ts, timeZone: timeZone))
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                Text(verbatim: entry.write.tool)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize()
                Text(verbatim: Formatting.homePath(entry.write.path))
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(entry.write.path)
                Spacer(minLength: 0)
                if let diff = entry.diff { DiffCounts(hunks: diff.hunks) }
                if history != nil {
                    Button(FileHistoryText.button) {
                        historyModel = FileHistoryModel(
                            runId: runId, path: entry.write.path, client: history)
                    }
                    .buttonStyle(.secondaryPill)
                    .fixedSize()
                    .accessibilityLabel("\(FileHistoryText.button) of \(entry.write.path)")
                }
            }
            if let diff = entry.diff {
                DiffFileView(
                    header: DiffFileHeader(
                        path: entry.write.path, badge: .changed, oldPath: nil),
                    diff: diff, embedded: true
                )
                .padding(.vertical, Tokens.Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .diffCard()
            } else if let note = entry.note {
                TabNote(note)
            }
        }
    }
}
