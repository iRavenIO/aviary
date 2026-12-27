import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Review page of the sidebar: the runs whose changes wait for
/// the person, then the runs still going, then those that are decided, a card each. A row opens
/// the Review window of that run, as the chip of the Runs page does.
struct ReviewPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AppModel
    @State private var list: ReviewListModel
    private let now: () -> Date
    /// Opens another page of the window, for the button of the empty page.
    private let open: (SidebarPage) -> Void
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    /// The run whose Undo is running, and the sentence of a failed Undo.
    @State private var undoing: String?
    @State private var undoFailure: String?

    /// `list` and `now` are for tests and renders; the app passes only the model.
    init(
        model: AppModel, list: ReviewListModel? = nil, now: @escaping () -> Date = { Date() },
        open: @escaping (SidebarPage) -> Void = { _ in }
    ) {
        self.model = model
        self.open = open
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
        .toast(undoFailure ?? (serviceReachable ? list.errorLine : nil))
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

    private var isEmpty: Bool { list.items.isEmpty && list.live.isEmpty }

    private var page: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Review", subtitle: list.loaded && !isEmpty ? waitingSentence : nil)
            if !isEmpty {
                card(Self.waitingTitle, waiting)
                // The runs still going, with their changes so far.
                card(Self.liveTitle, list.live, note: Self.liveNote)
                card(Self.decidedTitle, decided)
            } else if !list.loaded {
                ContentShape(sentence: Self.loadingSentence) {
                    card(Self.waitingTitle, Self.sampleItems)
                }
            } else if list.errorLine != nil, serviceReachable {
                ProblemStateView(
                    .failed, title: "The changes could not be read",
                    message: "The background service did not answer for every run.",
                    kept: "The runs and their changes are kept.", actionTitle: "Try again"
                ) { Task { await list.refresh(runs: model.runs) } }
                .fillsPage()
            } else {
                EmptyStateView(
                    symbol: Tokens.Icons.Thing.review.symbol, title: Self.emptyTitle,
                    message: Self.emptyMessage, actionTitle: "Show runs"
                ) { open(.runs) }
                .fillsPage()
            }
        }
        .pageColumn()
    }

    static let waitingTitle = "Waiting for you"
    static let liveTitle = "Still running"
    static let decidedTitle = "Decided"
    static let liveNote =
        "These runs are still going. Their changes can be applied each time the agent ends a turn."
    static let emptyTitle = "No changes to review"
    static let emptyMessage =
        "When a run ends, the files it changed wait here until you apply or discard them."
    static let loadingSentence = "Reading the runs with changes."

    private var waiting: [ReviewListItem] { list.items.filter { $0.state.isOpen } }
    private var decided: [ReviewListItem] { list.items.filter { !$0.state.isOpen } }

    /// The line under the title: what waits, and how many runs are decided.
    private var waitingSentence: String {
        Self.sentence(
            files: waiting.reduce(0) { $0 + $1.changeCount }, runs: waiting.count,
            decided: decided.count)
    }

    static func sentence(files: Int, runs: Int, decided: Int) -> String {
        var text = "Nothing waits for you."
        if runs > 0 {
            let of = runs == 1 ? "1 run" : "\(runs) runs"
            text =
                files == 1
                ? "1 file of \(of) waits for you." : "\(files) files of \(of) wait for you."
        }
        switch decided {
        case 0: return text
        case 1: return text + " 1 run is decided."
        default: return text + " \(decided) runs are decided."
        }
    }

    /// Runs that stand for the real ones while those are read; nobody sees their words.
    private static let sampleItems = ["The first task", "Another task of a run"].map {
        ReviewListItem(
            run: RunSummary(
                id: $0, projectId: "project", agentId: "agent", state: .completed,
                startedAt: 0, endedAt: 0, cwd: "", profile: "", title: $0),
            changeSetId: $0, changeCount: 4, state: .pending)
    }

    // MARK: Rows

    /// One card with a hairline between its rows; nothing where there is no row.
    @ViewBuilder private func card(
        _ title: String, _ items: [ReviewListItem], note: String? = nil
    ) -> some View {
        if !items.isEmpty {
            SectionCard(title) {
                VStack(alignment: .leading, spacing: 0) {
                    if let note {
                        Text(note)
                            .avStyle("body")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, Tokens.Spacing.s)
                    }
                    ForEach(items) { item in
                        if item.id != items.first?.id {
                            ListRowLine()
                        }
                        row(item)
                    }
                }
            }
        }
    }

    /// The whole row opens the review; its button says so. Undo stands beside it.
    private func row(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            words(item).allowsHitTesting(false)
            // The row keeps Undo while the daemon names an apply to undo.
            if let applyId = item.undoableApplyId, !item.isLive {
                Button("Undo") { undo(item, applyId: applyId) }
                    .buttonStyle(.secondaryPill(busy: undoing == item.runId))
                    .disabled(undoing != nil)
                    .accessibilityLabel("Undo the last apply of \(heading(item))")
            }
            Button("Review") { openReview(item) }
                .buttonStyle(.secondaryPill)
                .accessibilityLabel(spoken(item))
        }
        .padding(.vertical, Tokens.Spacing.s)
        .background { ReviewRowGround { openReview(item) } }
        .help(item.run.cwd)
    }

    private func openReview(_ item: ReviewListItem) {
        openWindow(id: ReviewWindowID.scene, value: item.run.id)
    }

    /// The name and the facts under it at the left, the state and the numbers at the right.
    private func words(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: heading(item))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: facts(item))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !item.isLive, item.state != .pending { stateWord(item) }
            if let lines = item.linesText {
                Text(verbatim: lines)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize()
            }
            Text(verbatim: item.countText)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .fixedSize()
        }
    }

    /// What became of a set that is not simply open, as an icon and a word.
    private func stateWord(_ item: ReviewListItem) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if let symbol = status(item).symbol {
                LineIcon(symbol).foregroundStyle(
                    item.state == .applied ? Color.av.stateRunning : Color.av.textTertiary)
            }
            Text(verbatim: item.state.title)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        }
        .fixedSize()
    }

    /// "pet-shop · Claude Code · ended 1 day ago", without the project where it is the name already.
    private func facts(_ item: ReviewListItem) -> String {
        let project = names.shown(item.projectName)
        return [
            project == heading(item) ? nil : project, RunsRowMapper.agentName(item.agentId),
            item.liveText.map(Self.lowerFirst) ?? endedText(item),
        ].compactMap { $0 }.joined(separator: " \(RunNaming.separator) ")
    }

    private static func lowerFirst(_ text: String) -> String {
        text.prefix(1).lowercased() + text.dropFirst()
    }

    private func spoken(_ item: ReviewListItem) -> String {
        [
            heading(item), facts(item), item.countText, item.linesText.map { "\($0) lines" },
            item.isLive ? "Still running" : item.state.title,
        ].compactMap { $0 }.joined(separator: ", ") + ". Open the review."
    }

    /// The projects of this page, to say which of them need their code.
    private var names: ProjectNames { ProjectNames((list.items + list.live).map(\.projectName)) }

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
    private func heading(_ item: ReviewListItem) -> String {
        if let title = item.title, !title.isEmpty { return title }
        return names.shown(item.projectName)
    }

    private func status(_ item: ReviewListItem) -> AviaryDesignSystem.ChangeStatus {
        AviaryDesignSystem.ChangeStatus(rawValue: item.state.rawValue) ?? .none
    }

    private func endedText(_ item: ReviewListItem) -> String {
        guard let ended = item.endedAt else { return "not ended" }
        return "ended " + RunRowText.age(now().timeIntervalSince(ended))
    }
}

/// The ground of a row: it takes the click and lights up under the pointer. The keyboard and
/// VoiceOver use the row's button, so a run is not read twice.
private struct ReviewRowGround: View {
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
            .fill(hovered ? Color.av.rowHover : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            .onHover { hovered = $0 }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
            // The words stand at the card's inner edge; the light reaches past them.
            .padding(.horizontal, -ListRowStyle.reach)
            .accessibilityHidden(true)
    }
}
