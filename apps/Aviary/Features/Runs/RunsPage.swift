import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// Spec 5.2 with the first-version rulings (S11): header, search field, filter chips, the runs
/// as rows, and a detail pane for the selected run. No New Run button: a run starts in a
/// terminal.
struct RunsPage: View {
    @Bindable var model: AppModel
    /// The clock for the row times. Tests pass a fixed one.
    private let now: () -> Date
    @State private var stopping: RunSummary?
    @Environment(\.openWindow) private var openWindow

    init(model: AppModel, now: @escaping () -> Date = { Date() }) {
        self.model = model
        self.now = now
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(spacing: Tokens.Spacing.m) {
                PageHeader(title: "Runs")
                Spacer(minLength: Tokens.Spacing.m)
                searchField
            }

            FilterChips(
                options: RunFilter.allCases.map { (id: $0, title: $0.title) },
                selection: $model.filter)

            if let error = model.actionError {
                Text(error)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
            }

            content
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
        // Asks the daemon about the change sets of ended runs when the list changes (test UX-4).
        .task(id: model.runs) { await model.changes.refresh(runs: model.runs) }
        .alert(
            "Stop this run?", isPresented: stopAlertShown, presenting: stopping
        ) { run in
            Button("Stop", role: .destructive) { Task { await model.stop(run: run.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(AppModel.stopConfirmation)
        }
    }

    private func openReview(_ run: RunSummary) {
        openWindow(id: ReviewWindowID.scene, value: run.id)
    }

    private var stopAlertShown: Binding<Bool> {
        Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })
    }

    private var searchField: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.av.textTertiary)
            TextField("Search runs…", text: $model.searchText)
                .textFieldStyle(.plain)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .frame(width: 260, height: 32)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
        .accessibilityLabel("Search runs")
    }

    @ViewBuilder private var content: some View {
        if model.runs.isEmpty {
            EmptyState(message: emptyMessage)
        } else if model.visibleRuns.isEmpty {
            EmptyState(message: Text("No runs match the filter or the search."))
        } else {
            HStack(alignment: .top, spacing: Tokens.Spacing.l) {
                list
                if let run = model.selectedRun {
                    RunDetailPane(
                        run: run, duration: model.duration(of: run),
                        chip: model.changes.chip(for: run),
                        eventsClient: model.changesClient as? any EventsClient,
                        onReview: { openReview(run) },
                        onStop: { stopping = run },
                        onClose: { model.selectedRunID = nil }
                    )
                    .frame(width: 340)
                }
            }
        }
    }

    /// Spec 5.22: "No runs yet. Open Terminal, go to a project folder and run claude." When the
    /// daemon does not answer, the list is empty for another reason, so the page says that.
    private var emptyMessage: Text {
        if case .unreachable(let reason) = model.service {
            return Text("Aviary's background service isn't running. \(reason)")
        }
        return Text("No runs yet. Open Terminal, go to a project folder and run ")
            + Text("claude").font(Font.av(Tokens.textStyle("mono")))
            + Text(".")
    }

    /// Rows without a scroll view while they fit, a scroll view when they do not.
    private var list: some View {
        ViewThatFits(in: .vertical) {
            rows.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { rows }
        }
        .frame(maxWidth: .infinity)
    }

    private var rows: some View {
        VStack(spacing: Tokens.Spacing.s) {
            ForEach(model.visibleRuns, id: \.id) { run in
                row(run)
            }
        }
    }

    private func row(_ run: RunSummary) -> some View {
        // The row's own menu lists actions the preview does not have, so it is hidden; the
        // context menu below holds the actions that work.
        RunRow(
            RunsRowMapper.model(run, now: now(), chip: model.changes.chip(for: run)),
            selected: run.id == model.selectedRunID,
            showsMenu: false, showsChange: true
        )
        .contentShape(Rectangle())
        .onTapGesture { model.selectedRunID = run.id }
        .contextMenu {
            if Formatting.isActive(run.state) {
                Button("Stop") { stopping = run }
            }
            if RunsRowMapper.hasChanges(model.changes.chip(for: run)) {
                Button("Review changes") { openReview(run) }
            }
            if RunsFolder.exists(run.outputFolder) {
                Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
            }
            Button("Copy Run ID") { RunsFolder.copy(run.id) }
        }
    }
}

/// Turns a `RunSummary` into what `RunRow` shows.
enum RunsRowMapper {
    /// The change chip of the design system for a daemon chip. The run state and the change
    /// status stay apart (test UX-4): a pending change and a direct write differ in symbol
    /// and in text.
    static func changeStatus(_ chip: RunChangeChip) -> AviaryDesignSystem.ChangeStatus {
        AviaryDesignSystem.ChangeStatus(rawValue: chip.status.rawValue) ?? .none
    }

    /// Whether the run has a change set the window can show.
    static func hasChanges(_ chip: RunChangeChip) -> Bool { chip.status != .none }

    static func model(_ run: RunSummary, now: Date, chip: RunChangeChip = .none) -> RunRowModel {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        let started = run.startedAt.map(Formatting.date(from:))
        let ended = run.endedAt.map(Formatting.date(from:))
        return RunRowModel(
            id: run.id, agentName: agentName(run.agentId), agentColor: agentColor(run.agentId),
            projectName: run.projectId, state: state,
            elapsed: started.map { now.timeIntervalSince($0) },
            endedAgo: ended.map { now.timeIntervalSince($0) },
            change: changeStatus(chip), toReview: chip.toReview, applied: chip.applied)
    }

    // Spec spells out three agents (4.3); any other id is shown as it is.
    static func agentName(_ id: String) -> String {
        switch id {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "droid": "Droid"
        default: id
        }
    }

    static func agentColor(_ id: String) -> Color {
        switch id {
        case "codex": Color.av.agentCodex
        case "droid": Color.av.agentDroid
        default: Color.av.agentClaudeCode
        }
    }
}

/// The few things the page does with the file system and the pasteboard.
enum RunsFolder {
    static func exists(_ path: String?) -> Bool {
        guard let path else { return false }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
            && isFolder.boolValue
    }

    static func reveal(_ path: String?) {
        guard exists(path), let path else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension RunsRowMapper {
    /// The chip text of spec 4.3, as the Info rows and the tests read it.
    static func changeText(_ chip: RunChangeChip) -> String {
        changeStatus(chip).chipText(toReview: chip.toReview, applied: chip.applied)
    }
}
