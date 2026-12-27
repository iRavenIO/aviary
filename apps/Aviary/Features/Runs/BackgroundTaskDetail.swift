import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The sheet of one background task: it loads the `text` blobs that hold more than the events
/// (the whole command, the whole log, the input of the writes of the named files) and draws
/// the task again with them. Nothing is opened on the Mac and no text is run.
struct BackgroundTaskSheet: View {
    let runId: String
    let events: [Event]
    let taskId: Int
    let runActive: Bool
    let loader: (any EventBlobLoading)?
    let timeZone: TimeZone
    let onClose: () -> Void
    @State private var texts: [Int: String] = [:]
    @State private var loading = false

    var body: some View {
        let found = BackgroundTasks.tasks(from: events, texts: texts, runActive: runActive)
            .first { $0.id == taskId }
        Group {
            if let found {
                BackgroundTaskDetail(
                    item: found, partNote: partNote(found), timeZone: timeZone, onClose: onClose
                )
                .task(id: found.blobIds) { await load(found.blobIds) }
            } else {
                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                    ResultLine(
                        text: "This task was not found. Its run may have been deleted.",
                        tone: .failure)
                    Button("Close", action: onClose)
                        .buttonStyle(.secondaryPill)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(Tokens.Spacing.xl)
                .frame(minWidth: 640, minHeight: 200, alignment: .topLeading)
                .background(Color.av.bgPopover)
            }
        }
    }

    private func partNote(_ found: RunBackgroundTask) -> String {
        if loader == nil { return BackgroundTasks.noLoaderNote }
        return loading ? BackgroundTasks.loadingNote : BackgroundTasks.partialNote
    }

    /// Loads each blob once; one that fails keeps the event's own text.
    private func load(_ ids: [Int]) async {
        guard let loader else { return }
        let wanted = ids.filter { texts[$0] == nil }
        guard !wanted.isEmpty else { return }
        loading = true
        defer { loading = false }
        for id in wanted {
            if Task.isCancelled { return }
            guard
                let blob = try? await loader.blob(
                    runId: runId, eventId: id, name: TraceKeys.blobText)
            else { continue }
            let data = blob.data
            let text = await Task.detached(priority: .userInitiated) {
                EventDetail.decode(data)
            }.value
            // Bytes that are not text stay as the event's summary.
            if let text { texts[id] = text }
        }
    }
}

/// What the sheet draws, in the style of the event detail window: the whole
/// command, the whole log and the files the command names; a click on a file shows its
/// content in the same sheet, with Back. All text is drawn verbatim and was guarded by Core.
struct BackgroundTaskDetail: View {
    let item: RunBackgroundTask
    /// What a part that holds only the start of its text says.
    let partNote: String
    let timeZone: TimeZone
    let onClose: () -> Void
    @State private var openFile: String?

    init(
        item: RunBackgroundTask, partNote: String = BackgroundTasks.noLoaderNote,
        timeZone: TimeZone = .current, initialFile: String? = nil,
        onClose: @escaping () -> Void
    ) {
        self.item = item
        self.partNote = partNote
        self.timeZone = timeZone
        self.onClose = onClose
        self._openFile = State(initialValue: initialFile)
    }

    private var file: BackgroundFile? {
        openFile.flatMap { path in item.files.first { $0.path == path } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            header
            AvScroll {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                    if let file {
                        filePart(file)
                    } else {
                        taskParts
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            HStack {
                Button(file == nil ? "Copy the command" : "Copy the content") {
                    RunsFolder.copy(copyText)
                }
                .buttonStyle(.secondaryPill)
                .disabled(copyText.isEmpty)
                Spacer(minLength: 0)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 440, idealHeight: 520)
        .background(Color.av.bgPopover)
    }

    private var copyText: String {
        if let file { return file.content ?? "" }
        return item.command
    }

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if file != nil {
                Button {
                    openFile = nil
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.secondaryPill)
                .keyboardShortcut("[", modifiers: .command)
            }
            Text(verbatim: file?.path ?? item.title)
                .font(Font.av(Tokens.textStyle("dialogTitle")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Tokens.Spacing.m)
            StateBadge(
                item.state.word, tone: BackgroundTasksSection.color(item.state),
                symbol: BackgroundTasksSection.symbol(item.state))
            Button("Close", action: onClose)
                .buttonStyle(.secondaryPill)
                .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: The task

    @ViewBuilder private var taskParts: some View {
        part("Details") {
            table([
                ("State", item.state.word),
                ("Started", EventRows.time(item.ts, timeZone: timeZone)),
                ("Tool", EventRows.safe(item.tool, limit: 100)),
                ("Task id", item.shellId ?? "Not reported"),
            ])
        }
        part("Command") {
            if item.command.isEmpty {
                message(BackgroundTasks.commandNotRecorded)
            } else {
                mono(item.command)
                if item.commandIsCut { message(partNote) }
            }
        }
        part("Log") {
            if item.log.isEmpty {
                message("No output was recorded.")
            }
            ForEach(item.log) { entry in
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                        Text(verbatim: EventRows.time(entry.ts, timeZone: timeZone))
                            .monospacedDigit()
                        Text(entry.kind.heading)
                        if entry.isError {
                            Label("Error", systemImage: Tokens.Icons.State.failed.symbol)
                                .foregroundStyle(Color.av.errorWord)
                        }
                    }
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityElement(children: .combine)
                    if entry.text.isEmpty {
                        message("The result is empty.")
                    } else {
                        mono(entry.text)
                    }
                    if entry.isPartial { message(partNote) }
                }
            }
            if item.logIsCut { message(BackgroundTasks.logCutNote) }
        }
        part("Files") {
            if item.files.isEmpty {
                message("The command names no file.")
            }
            ForEach(item.files) { file in
                Button {
                    openFile = file.path
                } label: {
                    HStack(spacing: Tokens.Spacing.s) {
                        Image(systemName: "doc.text")
                            .font(.av(symbol: Tokens.SymbolSize.regular))
                            .foregroundStyle(Color.av.textSecondary)
                            .accessibilityHidden(true)
                        Text(verbatim: file.path)
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.link)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Tokens.Spacing.s)
                        if file.content == nil {
                            Text(BackgroundTasks.notRecorded)
                                .font(Font.av(Tokens.textStyle("caption")))
                                .foregroundStyle(Color.av.textSecondary)
                                .fixedSize()
                        }
                    }
                }
                .buttonStyle(ContextRowButtonStyle())
                .help(file.path)
                .accessibilityLabel("Show \(file.path)")
            }
        }
    }

    // MARK: A file

    @ViewBuilder private func filePart(_ file: BackgroundFile) -> some View {
        part("Content") {
            if let content = file.content {
                if content.isEmpty { message("The file is empty.") } else { mono(content) }
            } else {
                message(file.note ?? BackgroundTasks.notRecorded)
            }
        }
    }

    // MARK: Parts

    private func part<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title)
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textSecondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func mono(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Font.av(Tokens.textStyle("mono")))
            .foregroundStyle(Color.av.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Tokens.Spacing.m)
            .background(
                Color.av.bgWindow,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }

    private func message(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Font.av(Tokens.textStyle("body")))
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func table(_ rows: [(String, String)]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider().overlay(Color.av.separator) }
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.l) {
                    Text(verbatim: row.0)
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(Color.av.textSecondary)
                        .frame(width: 160, alignment: .leading)
                    Text(verbatim: row.1)
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
