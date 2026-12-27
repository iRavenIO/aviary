import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The first screen of the app, top to bottom: the title row with the
/// one main button, the notice of an open network, the numbers that matter, the newest runs as
/// a table, then the base image, how to start a run in the terminal, the changes waiting and
/// the background service in as many columns as the width holds. Before the first run the page
/// says what to do. It fills the window's width, and lists more runs when the window is tall.
/// It shows only what the app model already holds; it asks the daemon nothing. The run list
/// carries no token total and no model, so the page shows neither.
struct DashboardPage: View {
    let model: AppModel
    /// Opens another page of the window (the base image action lives on Images).
    var open: (SidebarPage) -> Void = { _ in }
    /// The clock for the row times. Tests pass a fixed one.
    var now: () -> Date = { Date() }
    /// The page's own words as they are shown. Tests pass longer ones, to see that the page
    /// has room for another language.
    var words: (String) -> String = { $0 }

    /// How many of the newest runs the page lists: the most of these that fit the window's
    /// height without a scroll bar, else the last.
    // The numbers of runs in the Recent runs card.
    static let recentCounts = [15, 10, 5]
    static var recentCount: Int { recentCounts.last ?? 5 }

    /// What the page can say about the runs.
    enum Content: Equatable { case loading, away, firstUse, runs }

    static func content(service: ServiceState, hasRuns: Bool) -> Content {
        if hasRuns { return .runs }
        switch service {
        case .running: return .firstUse
        case .starting, .building: return .loading
        case .unreachable: return .away
        }
    }

    private var content: Content {
        Self.content(service: model.service, hasRuns: !model.runs.isEmpty)
    }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one. A tall window
        // lists more of the newest runs.
        ViewThatFits(in: .vertical) {
            ForEach(Self.recentCounts, id: \.self) { count in
                page(recent: count).frame(maxHeight: .infinity, alignment: .top)
            }
            ScrollView { page(recent: Self.recentCount) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func page(recent: Int) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow(words("Dashboard"), subtitle: subtitle.map(words)) {
                // On first use the button stands in the page's card, once.
                if content != .firstUse { newRunButton }
            }
            // Shown while a run has an open network; it has no close control.
            if OpenNetworkNotice.shows(activeRuns: model.activeRuns) {
                NoticeCard(
                    title: words(OpenNetworkNotice.title), message: words(OpenNetworkNotice.body),
                    symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
            }
            switch content {
            case .runs:
                StatTileRow(tiles)
                recentCard(count: recent)
            case .firstUse: firstUseCard.pageCard()
            case .loading: loading
            case .away: awayCard.pageCard()
            }
            AdaptiveGrid(minWidth: PageLayout.columnMinWidth) {
                baseImageCard
                startCard
                if content == .runs { changesCard }
                serviceCard
            }
        }
        .pageColumn()
    }

    /// Nothing is said about the runs while the service does not answer.
    private var subtitle: String? {
        // While the page loads the line is there, so nothing moves when the runs arrive.
        if content == .loading { return Self.loadingSentence }
        guard model.service.isRunning else { return nil }
        return content == .firstUse ? Self.noRunsSentence : runsNowSentence
    }

    // MARK: New Run

    @ViewBuilder private var newRunButton: some View {
        let button = Button(words("New Run")) { newRun() }
            .disabled(model.serviceAwayReason != nil)
            .help(model.serviceAwayReason ?? "Start an agent on a task")
        // A page has one main button. While there is no base image, that is the build.
        if baseImageNeeded {
            button.buttonStyle(.secondaryPill)
        } else {
            button.buttonStyle(.primaryPill)
        }
    }

    /// Goes to the Runs page, which shows the New Run sheet, as the menu bar panel does.
    private func newRun() {
        open(.runs)
        model.newRunShown = true
    }

    // MARK: First use, loading, no service

    @ViewBuilder private var firstUseCard: some View {
        if baseImageNeeded {
            EmptyStateView(
                symbol: "shippingbox", title: words("Build the base image first"),
                message: words(
                    "Every run starts from it, and it is built once. Then you can start your first run."
                ),
                actionTitle: words(Self.buildTitle)
            ) { open(.images) }
        } else {
            EmptyStateView(
                symbol: "play", title: words("Start your first run"),
                message: words(
                    "Say what the agent should do and choose the project folder. The agent works in a virtual machine of its own."
                ),
                actionTitle: words("New Run")
            ) { newRun() }
        }
    }

    private var loading: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            ContentShape(sentence: Self.loadingSentence) {
                StatTileRow(
                    ["Running", "Paused", "To review", "Free disk", "Runs"].map {
                        StatTileItem($0, value: "00", detail: "Two words", symbol: "circle")
                    })
            }
            SectionCard(words("Recent runs")) {
                ContentShape(sentence: Self.loadingSentence) { table(Self.sampleRuns) }
            }
        }
    }

    /// Runs that stand for the real ones while those are read; nobody sees their words.
    private static let sampleRuns = ["project-one", "second-project", "third"].map {
        RunSummary(
            id: $0, projectId: $0, agentId: "agent", state: .completed, startedAt: 0,
            endedAt: 600_000_000, cwd: "", profile: "", title: "The task of the run")
    }

    static let loadingSentence = "Reading the runs."

    /// The notice of the frame says what happened and has the button.
    private var awayCard: some View {
        ProblemStateView(
            .offline, title: words("The runs are not known now"),
            message: words("They show here as soon as Aviary's background service answers."),
            kept: words(ServiceNoticeText.kept))
    }

    // MARK: Numbers

    private var runningCount: Int { model.runs.filter { $0.state == .running }.count }
    private var pausedCount: Int { model.runs.filter { $0.state == .paused }.count }

    /// What is about to run, in the words of the table: "1 queued", "1 starting".
    private var comingRuns: String? {
        let parts = [AviaryKit.RunState.queued, .starting].compactMap { state -> String? in
            let count = model.runs.filter { $0.state == state }.count
            return count > 0 ? "\(count) \(Self.stateWord(state).lowercased())" : nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The runs whose change chip has rows waiting. The chips are those the Runs page has
    /// already asked for; the Dashboard asks the daemon nothing.
    private var runsWithChanges: [(run: RunSummary, chip: RunChangeChip)] {
        newestRuns(model.runs).compactMap { run in
            let chip = model.changes.chip(for: run)
            return chip.toReview > 0 ? (run, chip) : nil
        }
    }

    private var changesToReview: Int { runsWithChanges.reduce(0) { $0 + $1.chip.toReview } }

    /// The disk the runs take, from the sizes the daemon last measured; nil when none is known.
    private var runDiskBytes: Int64? {
        let sizes = model.runs.compactMap(\.diskBytes)
        return sizes.isEmpty ? nil : sizes.reduce(0, +)
    }

    private var tiles: [StatTileItem] {
        [
            StatTileItem(
                words("Running"), value: "\(runningCount)",
                detail: comingRuns.map(words),
                symbol: "play"),
            StatTileItem(words("Paused"), value: "\(pausedCount)", symbol: "pause"),
            StatTileItem(
                words("To review"), value: "\(changesToReview)",
                detail: runsWithChanges.isEmpty
                    ? nil : words(Self.inRuns(runsWithChanges.count)),
                symbol: "checkmark.circle"),
            StatTileItem(
                words("Free disk"),
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? words("Not known"),
                detail: runDiskBytes.map { words("Runs use \(Formatting.byteSize($0))") },
                symbol: "internaldrive"),
            StatTileItem(
                words("Runs"), value: "\(model.runs.count)",
                detail: endedCount > 0 ? words("\(endedCount) ended") : nil,
                symbol: "square.stack.3d.up"),
        ]
    }

    private var endedCount: Int {
        model.runs.filter { [.completed, .failed, .interrupted].contains($0.state) }.count
    }

    static func inRuns(_ count: Int) -> String { count == 1 ? "In 1 run" : "In \(count) runs" }

    /// The line under the title: what runs now, in words.
    var runsNowSentence: String {
        switch model.activeRunCount {
        case 0: return "No run is active."
        case 1: return "1 run is active."
        case let n: return "\(n) runs are active."
        }
    }

    // MARK: Recent runs

    private func newestRuns(_ runs: [RunSummary]) -> [RunSummary] {
        // The order of the Runs list.
        runs.sorted(by: Formatting.newestFirst)
    }

    private func recentCard(count: Int) -> some View {
        SectionCard(words("Recent runs")) {
            let recent = Array(newestRuns(model.runs).prefix(count))
            table(recent)
        } accessory: {
            Button(words("Show all")) { open(.runs) }.buttonStyle(.secondaryPill).fixedSize()
                .accessibilityLabel("Show all runs")
        }
    }

    /// The names of the projects this page shows.
    private var names: ProjectNames { ProjectNames(model.runs) }

    /// The widest form that fits: the table with fewer and fewer columns, then the rows of the
    /// Runs list.
    private func table(_ runs: [RunSummary]) -> some View {
        ViewThatFits(in: .horizontal) {
            ForEach(DashboardColumn.sets, id: \.self) { columns in
                DashboardRunTable(
                    runs: runs, now: now(), chip: { model.changes.chip(for: $0) },
                    columns: columns, names: names, onOpen: openRun, words: words)
            }
            VStack(spacing: Tokens.Spacing.s) {
                ForEach(runs, id: \.id) { run in
                    RunListRow(
                        run: run, now: now(), chip: model.changes.chip(for: run),
                        selected: false, onOpen: { openRun(run) })
                }
            }
        }
    }

    static let noRunsSentence = "No run has started yet."

    /// Opens a run on the Runs page, as a click in the Runs list does.
    private func openRun(_ run: RunSummary) {
        model.selectedRunID = run.id
        open(.runs)
    }

    // MARK: Changes

    private var changesCard: some View {
        SectionCard(words("Changes to review")) {
            Group {
                if runsWithChanges.isEmpty {
                    EmptyNote(words(Self.noChangesSentence))
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(runsWithChanges.prefix(Self.recentCount), id: \.run.id) { entry in
                            changeRow(entry.run, chip: entry.chip)
                        }
                    }
                }
            }
            .cardFill()
        } accessory: {
            if !runsWithChanges.isEmpty {
                Button(words("Open Review")) { open(.review) }.buttonStyle(.secondaryPill)
                    .fixedSize()
            }
        }
    }

    static let noChangesSentence = "No changes are waiting for review."

    private func changeRow(_ run: RunSummary, chip: RunChangeChip) -> some View {
        let title = RunTitle.title(
            agent: RunsRowMapper.agentName(run.agentId), project: names.shown(run.projectId))
        let changes = RunsRowMapper.changeText(chip)
        return Button {
            openRun(run)
        } label: {
            RowCard(title, subtitle: words(changes))
        }
        .buttonStyle(.plain)
        // The words of the row stand under the card's title; its light reaches beyond them.
        .padding(.horizontal, -Tokens.Spacing.m)
        .help(title + "\n" + run.cwd)
        .accessibilityLabel("\(title), \(changes). Open the run.")
    }

    // MARK: Service

    private var serviceCard: some View {
        SectionCard(words("Background service")) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                stateLine(serviceSign, serviceHeadline, detail: serviceDetail)
                KeyValueTable(rows: serviceRows)
            }
            .cardFill()
        }
    }

    /// A state in a card: its sign in the state's colour, its word, and a sentence under it.
    private func stateLine(_ sign: (symbol: String, tone: Color), _ word: String, detail: String?)
        -> some View
    {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: sign.symbol)
                .font(.av(symbol: Tokens.SymbolSize.large))
                .foregroundStyle(sign.tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(words(word))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                if let detail {
                    Text(words(detail))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .readableLine()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// The version and protocol of a running service, the active runs and the app version.
    private var serviceRows: [KeyValueRow] {
        var rows: [KeyValueRow] = []
        if case .running(let daemonVersion, let protocolVersion) = model.service {
            rows.append(KeyValueRow(key: words("Version"), value: daemonVersion))
            rows.append(KeyValueRow(key: words("Protocol"), value: "\(protocolVersion)"))
        }
        // Not a number while nothing is known about the runs.
        if model.service.isRunning || content == .runs {
            rows.append(KeyValueRow(key: words("Active runs"), value: "\(model.activeRunCount)"))
        }
        rows.append(KeyValueRow(key: words("App"), value: model.appVersion))
        return rows
    }

    private var serviceHeadline: String {
        switch model.service {
        case .starting: return "Starting"
        case .running: return "Running"
        case .unreachable: return "Not reachable"
        case .building: return "Building the base image"
        }
    }

    private var serviceDetail: String? {
        switch model.service {
        // The version and protocol are rows of the card's table.
        case .running: return nil
        case .unreachable(let message): return message
        case .building: return "The service is stopped while the image builds."
        case .starting: return nil
        }
    }

    private var serviceSign: (symbol: String, tone: Color) {
        switch model.service {
        case .running: return (Tokens.Icons.State.done.symbol, Color.av.stateRunning)
        case .unreachable: return (Tokens.Icons.State.failed.symbol, Color.av.degraded)
        case .starting: return ("clock", Color.av.relaxed)
        case .building: return ("hammer", Color.av.relaxed)
        }
    }

    // MARK: Base image

    private var baseImageCard: some View {
        SectionCard(words("Base image")) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if baseImageLoading {
                    ContentShape(sentence: Self.baseImageLoadingSentence) {
                        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                            stateLine(
                                (Tokens.Icons.State.done.symbol, Color.av.textTertiary),
                                "Up to date, version 1", detail: nil)
                            KeyValueTable(rows: Self.sampleImageRows)
                        }
                    }
                } else {
                    stateLine(baseImageSign, baseImageWord, detail: baseImageDetail)
                    if !baseImageRows.isEmpty { KeyValueTable(rows: baseImageRows) }
                }
                if let action = baseImageAction {
                    Button(words(action)) { open(.images) }
                        .buttonStyle(AviaryPillButtonStyle(kind: baseImageButton))
                }
            }
            .cardFill()
        } accessory: {
            if baseImageAction == nil {
                Button(words("Images")) { open(.images) }.buttonStyle(.secondaryPill).fixedSize()
                    .accessibilityLabel("Open the Images page")
            }
        }
    }

    static let baseImageLoadingSentence = "Reading the state of the base image."

    /// The state has not arrived yet; the card shows the shape of the three facts that come.
    private var baseImageLoading: Bool {
        if case .unreachable = model.service { return false }
        return baseImageStatus == nil
    }

    private static let sampleImageRows = [
        KeyValueRow(key: "Size", value: "0.0 GiB"), KeyValueRow(key: "Built", value: "just now"),
        KeyValueRow(key: "Project images", value: "0"),
    ]

    /// Whether no run can start before the base image is built. The first use says so itself.
    private var baseImageNeeded: Bool {
        baseImageStatus == .missing || baseImageStatus == .buildFailed
    }

    /// The build is the main button of the page while no run can start without it.
    private var baseImageButton: PillButtonKind { baseImageNeeded ? .primary : .secondary }

    /// What the image list holds about the base image: its size, when it was built and the
    /// project images made from it.
    private var baseImageRows: [KeyValueRow] {
        if case .unreachable = model.service { return [] }
        guard let base = model.baseImage, base.status != .missing else { return [] }
        var rows: [KeyValueRow] = []
        if let size = base.sizeBytes {
            rows.append(KeyValueRow(key: words("Size"), value: Formatting.byteSize(size)))
        }
        if let built = base.builtAt {
            let age = now().timeIntervalSince(Formatting.date(from: built))
            rows.append(KeyValueRow(key: words("Built"), value: words(RunRowText.age(age))))
        }
        rows.append(
            KeyValueRow(key: words("Project images"), value: "\(model.projectImages.count)"))
        return rows
    }

    /// The base image's state as the Images page shows it: the daemon's judgement
    /// before the image's own status. Nil while the service does not answer, or before the
    /// first answer.
    private var baseImageStatus: ImageStatus? {
        if case .unreachable = model.service { return nil }
        if model.isBuilding { return .building }
        switch model.baseState {
        case .missing: return model.baseImage?.status == .buildFailed ? .buildFailed : .missing
        case .outOfDate: return .outdated
        case .building: return .building
        case .current: return .ready
        case nil: break
        }
        switch model.baseImage?.status {
        case .ready, .inUse: return .ready
        case .building: return .building
        case .outdated: return .outdated
        case .buildFailed: return .buildFailed
        case .missing: return .missing
        case nil: return nil
        }
    }

    private var baseImageSign: (symbol: String, tone: Color) {
        switch baseImageStatus {
        case .ready, .inUse: return (Tokens.Icons.State.done.symbol, Color.av.stateRunning)
        case .building: return ("hammer", Color.av.textSecondary)
        case .outdated: return ("clock.arrow.circlepath", Color.av.relaxed)
        case .buildFailed: return (Tokens.Icons.State.failed.symbol, Color.av.degraded)
        case .missing: return ("questionmark.circle", Color.av.degraded)
        case nil: return ("questionmark.circle", Color.av.textTertiary)
        }
    }

    /// The state's word is the one of the Images page, with the version where there is one.
    private var baseImageWord: String {
        func versioned(_ state: BaseImageState) -> String {
            let word = BaseBuildText.words(state)
            guard let version = model.baseImage?.version, version > 0 else { return word }
            return "\(word), version \(version)"
        }
        switch baseImageStatus {
        case .ready, .inUse: return versioned(.current)
        case .outdated: return versioned(.outOfDate)
        case .building: return BaseBuildText.words(.building)
        case .buildFailed: return "The last build failed"
        case .missing: return BaseBuildText.words(.missing)
        case nil: return "Not known"
        }
    }

    private var baseImageDetail: String? {
        switch baseImageStatus {
        case .ready, .inUse: return nil
        case .outdated: return "A rebuild is advised."
        case .building:
            return model.automaticBuildReason.map(BaseBuildText.automatic)
                ?? "The Images page shows how far it is."
        case .buildFailed, .missing: return "A run needs the base image."
        case nil: return "The state is not known while the background service does not answer."
        }
    }

    static let buildTitle = "Open Images to build"

    /// The words of the button; every one opens the Images page, where the build is.
    private var baseImageAction: String? {
        switch baseImageStatus {
        // On first use the page's own card has this button.
        case .missing, .buildFailed: return content == .firstUse ? nil : Self.buildTitle
        case .outdated: return "Open Images to rebuild"
        case .building: return "Follow the build"
        case .ready, .inUse, nil: return nil
        }
    }

    // MARK: Runs

    /// The name from the bundled agent catalog, as the Runs page shows it.
    static func agentName(_ id: String) -> String { RunsRowMapper.agentName(id) }

    static func stateWord(_ state: AviaryKit.RunState) -> String {
        switch state {
        case .queued: return "Queued"
        case .starting: return "Starting"
        case .running: return "Running"
        case .paused: return "Paused"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        }
    }

    // MARK: Start a run

    private var startCard: some View {
        SectionCard(words("Start a run in the terminal")) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                Text(words("Go to a project folder and type:"))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
                commandLine
            }
            .cardFill()
        }
    }

    /// The command in one line, cut in the middle where it is long, so its folder and its end are
    /// read. The help has all of it, and Copy takes all of it.
    private var commandLine: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: model.displayCommand)
                .avStyle("mono")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.displayCommand)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(words("Copy")) {
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(model.displayCommand, forType: .string)
            }
            .buttonStyle(.quietPill)
            .fixedSize()
            .accessibilityLabel("Copy the command")
        }
        .padding(.leading, Tokens.Spacing.m)
        .padding(.trailing, Tokens.Spacing.xs)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(
            Color.av.well,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }
}

extension View {
    /// The content of a card in the grid: it takes the height of its row, so the cards beside
    /// each other end on one line.
    fileprivate func cardFill() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
