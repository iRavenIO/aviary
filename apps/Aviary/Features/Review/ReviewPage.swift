import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Review page of the sidebar (ruling G4, premium plan C4): the numbers first, then the runs
/// that have a change set as merge requests, one card per project, open ones first. A row opens
/// the Review window of that run, as the chip of the Runs page does.
struct ReviewPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AppModel
    @State private var list: ReviewListModel
    private let now: () -> Date
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    /// The run whose Undo is running, and the sentence of a failed Undo.
    @State private var undoing: String?
    @State private var undoFailure: String?

    /// `list` and `now` are for tests and renders; the app passes only the model.
    init(
        model: AppModel, list: ReviewListModel? = nil, now: @escaping () -> Date = { Date() }
    ) {
        self.model = model
        self.now = now
        _list = State(
            initialValue: list ?? ReviewListModel(client: model.changesClient))
    }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            page.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { page }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: model.runs) { await list.refresh(runs: model.runs) }
        // A slow timer: Apply, Undo and Discard change no run. The task ends when the page goes.
        // `refresh` keeps the earlier rows until it has the new ones, so the list does not flicker.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.refreshInterval))
                if Task.isCancelled { break }
                await list.refresh(runs: model.runs)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await list.refresh(runs: model.runs) }
        }
    }

    static let refreshInterval: Double = 5

    private var page: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Review", subtitle: Self.subtitle)
                .padding(.bottom, Tokens.Spacing.s)
            if list.items.isEmpty && list.live.isEmpty && !list.loaded {
                LoadingStateView(sentence: Self.loadingSentence).pageCard()
            } else if list.items.isEmpty && list.live.isEmpty {
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass", tint: .violet,
                    title: "Runs with changes", message: Self.emptyMessage
                )
                .pageCard()
            } else if !list.items.isEmpty {
                StatTileRow(tiles)
            }
            if serviceReachable, let line = list.errorLine {
                ResultLine(text: line, tone: .failure)
            }
            if let undoFailure {
                ResultLine(text: undoFailure, tone: .failure)
            }
            // C64, point 15: the runs still going, with their changes so far, above the rest.
            if !list.live.isEmpty {
                SectionCard(Self.liveTitle) {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text(Self.liveNote)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(list.live, id: \.id) { item in row(item) }
                    }
                }
            }
            // One card per project, projects with open merge requests first (premium plan C4).
            ForEach(list.groups) { group in
                SectionCard(group.project) {
                    VStack(spacing: Tokens.Spacing.xs) {
                        ForEach(group.items, id: \.id) { item in row(item) }
                    }
                }
            }
        }
        .pageColumn()
    }

    static let subtitle =
        "The changes of each finished run, as merge requests. Open one to review, approve and apply it."

    /// The numbers first (ruling G4): runs whose set still waits, the changes in them, and sets decided.
    private var tiles: [StatTileItem] {
        let waiting = list.items.filter { $0.state == .pending || $0.state == .partial }
        let changes = waiting.reduce(0) { $0 + $1.changeCount }
        let decided = list.items.count - waiting.count
        return [
            StatTileItem(
                "Runs waiting", value: "\(waiting.count)",
                tone: waiting.isEmpty ? nil : Color.av.accentChart),
            StatTileItem("Files waiting", value: "\(changes)"),
            StatTileItem("Decided", value: "\(decided)"),
        ]
    }

    static let liveTitle = "Live"
    static let liveNote =
        "These runs are still going. Their changes can be read now and applied once the run stops."
    static let emptyMessage = "No run has changes to review."
    static let loadingSentence = "Reading the runs with changes."

    private func row(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            Button {
                openWindow(id: ReviewWindowID.scene, value: item.run.id)
            } label: {
                rowLabel(item).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                "\(RunsRowMapper.agentName(item.agentId)), \(Self.heading(item)), "
                    + "\(item.countText)\(item.linesText.map { ", \($0) lines" } ?? ""), "
                    + "\(item.liveText ?? item.state.title). Open the review.")
            // C64: the row keeps Undo while the daemon names an apply to undo.
            if let applyId = item.undoableApplyId, !item.isLive {
                Button("Undo") { undo(item, applyId: applyId) }
                    .buttonStyle(.secondaryPill(busy: undoing == item.runId))
                    .disabled(undoing != nil)
                    .accessibilityLabel("Undo the last apply of \(Self.heading(item))")
            }
        }
        .rowCardFrame()
    }

    private func rowLabel(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            AgentBadge(
                RunsRowMapper.agentName(item.agentId),
                colour: RunsRowMapper.agentColor(item.agentId))
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: Self.heading(item))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: item.liveText ?? endedText(item))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            Spacer(minLength: Tokens.Spacing.m)
            Text(verbatim: item.countText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let lines = item.linesText {
                Text(verbatim: lines)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .monospacedDigit()
            }
            if item.isLive {
                liveChip
            } else {
                stateChip(item)
            }
        }
    }

    /// The chip of a run still going, in the running colour.
    private var liveChip: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Image(systemName: "dot.radiowaves.left.and.right")
            Text("Running")
        }
        .avStyle("caption")
        .foregroundStyle(Color.av.stateRunning)
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(Color.av.bgRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }

    private func undo(_ item: ReviewListItem, applyId: String) {
        guard undoing == nil else { return }
        undoing = item.runId
        Task {
            let failure = await AppliedUndo.run(
                client: model.changesClient, runId: item.runId, applyId: applyId)
            model.changes.invalidate(item.runId)
            if let notice = AppliedNotices.shared.current, notice.runId == item.runId,
                failure == nil
            {
                AppliedNotices.shared.clear(notice)
            }
            undoFailure = failure
            await list.refresh(runs: model.runs)
            undoing = nil
        }
    }

    /// The run's own name when it has one, else its project.
    static func heading(_ item: ReviewListItem) -> String {
        if let title = item.title, !title.isEmpty { return title }
        return item.projectName
    }

    private func stateChip(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if let symbol = status(item).symbol { Image(systemName: symbol) }
            Text(verbatim: item.state.title)
        }
        .avStyle("caption")
        .foregroundStyle(status(item).usesAccent ? Color.av.accent : Color.av.textSecondary)
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(Color.av.bgRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }

    private func status(_ item: ReviewListItem) -> AviaryDesignSystem.ChangeStatus {
        AviaryDesignSystem.ChangeStatus(rawValue: item.state.rawValue) ?? .none
    }

    private func endedText(_ item: ReviewListItem) -> String {
        guard let ended = item.endedAt else { return "Not ended" }
        return "Ended " + Formatting.duration(now().timeIntervalSince(ended)) + " ago"
    }
}
