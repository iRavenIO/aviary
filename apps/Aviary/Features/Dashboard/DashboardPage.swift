import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The first screen of the preview (rulings S2, G4 and H4), top to bottom: the title row with
/// the state of the background service, the preview notice, the numbers that matter (runs now,
/// changes to review, disk, runs in all), the newest runs as a table, then the changes
/// waiting, the base image, the service and how to start a run in as many columns as the width
/// holds. The page fills the window's width, and lists more runs when the window is tall. This
/// is not the per-run Dashboard tab of spec 5.6. It shows only what the app model already
/// holds; it asks the daemon nothing. The run list carries no token total and no model, so the
/// page shows neither.
struct DashboardPage: View {
    let model: AppModel
    /// Opens another page of the window (the base image action lives on Images).
    var open: (SidebarPage) -> Void = { _ in }
    /// The clock for the row times. Tests pass a fixed one.
    var now: () -> Date = { Date() }

    /// Exact words of ruling S3.
    static let noticeTitle = "Preview build"
    static let noticeBody =
        "This build does not keep Aviary's main security promise. The network of a run is not controlled, and your keys are not kept out of the VM. Use it only with projects and keys you would give the agent directly."

    /// How many of the newest runs the page lists: the most of these that fit the window's
    /// height without a scroll bar, else the last.
    // Spec is silent: the numbers of runs in the Recent runs card.
    static let recentCounts = [15, 10, 5]
    static var recentCount: Int { recentCounts.last ?? 5 }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one. A tall window
        // lists more of the newest runs.
        ViewThatFits(in: .vertical) {
            ForEach(Self.recentCounts, id: \.self) { count in
                content(recent: count).frame(maxHeight: .infinity, alignment: .top)
            }
            ScrollView { content(recent: Self.recentCount) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }

    private func content(recent: Int) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Dashboard", subtitle: runsNowSentence) {
                StateBadge(serviceHeadline, tone: serviceTone)
            }
            .padding(.bottom, Tokens.Spacing.s)
            // Always visible and has no close control (ruling S3).
            NoticeCard(
                title: Self.noticeTitle, message: Self.noticeBody,
                symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
            StatTileRow(tiles)
            recentCard(count: recent)
            AdaptiveGrid(minWidth: PageLayout.columnMinWidth) {
                changesCard
                baseImageCard
                serviceCard
                startCard
            }
        }
        .pageColumn()
    }

    // MARK: Numbers

    private var runningCount: Int { model.runs.filter { $0.state == .running }.count }
    private var standbyCount: Int { model.runs.filter { $0.state == .paused }.count }
    private var startingCount: Int {
        model.runs.filter { $0.state == .queued || $0.state == .starting }.count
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
        var items = [
            StatTileItem(
                "Running", value: "\(runningCount)",
                detail: startingCount > 0 ? "\(startingCount) starting" : nil,
                tone: runningCount > 0 ? Color.av.stateRunning : nil, symbol: "play.fill",
                tint: .teal),
            StatTileItem(
                "On standby", value: "\(standbyCount)",
                tone: standbyCount > 0 ? Color.av.statePaused : nil, symbol: "pause.fill",
                tint: .indigo),
            StatTileItem(
                "Changes to review", value: "\(changesToReview)",
                detail: runsWithChanges.isEmpty ? nil : Self.inRuns(runsWithChanges.count),
                tone: changesToReview > 0 ? Color.av.accentChart : nil,
                symbol: "checkmark.circle", tint: .orange),
            StatTileItem(
                "Free disk",
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown",
                symbol: "internaldrive", tint: .slate),
        ]
        if let used = runDiskBytes {
            items.append(
                StatTileItem(
                    "Used by runs", value: Formatting.byteSize(used), symbol: "externaldrive",
                    tint: .brown))
        }
        items.append(
            StatTileItem(
                "Runs", value: "\(model.runs.count)",
                detail: endedCount > 0 ? "\(endedCount) ended" : nil,
                symbol: "square.stack.3d.up", tint: .violet))
        return items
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
        // A run without a start time is queued and counts as the newest (ruling E73).
        runs.sorted { ($0.startedAt ?? .max) > ($1.startedAt ?? .max) }
    }

    private func recentCard(count: Int) -> some View {
        SectionCard("Recent runs") {
            let recent = Array(newestRuns(model.runs).prefix(count))
            if recent.isEmpty {
                EmptyNote(Self.noRunsSentence)
            } else {
                // The widest form that fits: the full table, the table without duration and
                // size, then the rows of the Runs list.
                ViewThatFits(in: .horizontal) {
                    runTable(recent, full: true)
                    runTable(recent, full: false)
                    VStack(spacing: Tokens.Spacing.s) {
                        ForEach(recent, id: \.id) { run in
                            RunListRow(
                                run: run, now: now(), chip: model.changes.chip(for: run),
                                selected: false, onOpen: { openRun(run) })
                        }
                    }
                }
            }
        } accessory: {
            if !model.runs.isEmpty {
                Button("Show all") { open(.runs) }.buttonStyle(.chip)
            }
        }
    }

    static let noRunsSentence = "No run has started yet."

    private func runTable(_ runs: [RunSummary], full: Bool) -> some View {
        DashboardRunTable(
            runs: runs, now: now(), chip: { model.changes.chip(for: $0) }, full: full,
            onOpen: openRun)
    }

    /// Opens a run on the Runs page, as a click in the Runs list does.
    private func openRun(_ run: RunSummary) {
        model.selectedRunID = run.id
        open(.runs)
    }

    // MARK: Changes

    private var changesCard: some View {
        SectionCard("Changes to review") {
            if runsWithChanges.isEmpty {
                EmptyNote(Self.noChangesSentence)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(runsWithChanges.prefix(Self.recentCount), id: \.run.id) { entry in
                        changeRow(entry.run, chip: entry.chip)
                    }
                }
            }
        } accessory: {
            if !runsWithChanges.isEmpty {
                Button("Open Review") { open(.review) }.buttonStyle(.chip)
            }
        }
    }

    static let noChangesSentence = "No changes are waiting for review."

    private func changeRow(_ run: RunSummary, chip: RunChangeChip) -> some View {
        Button {
            openRun(run)
        } label: {
            HStack(spacing: Tokens.Spacing.s) {
                Text(
                    RunTitle.title(
                        agent: RunsRowMapper.agentName(run.agentId), project: run.projectId)
                )
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                Spacer(minLength: Tokens.Spacing.s)
                ChangeStatusChip(
                    RunsRowMapper.changeStatus(chip), toReview: chip.toReview,
                    applied: chip.applied)
            }
            .rowCardFrame()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(RunTitle.title(agent: RunsRowMapper.agentName(run.agentId), project: run.projectId)), "
                + "\(RunsRowMapper.changeText(chip)). Open the run.")
    }

    // MARK: Service

    private var serviceCard: some View {
        SectionCard("Background service") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(serviceHeadline)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                    if let detail = serviceDetail {
                        Text(detail)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .readableLine()
                    }
                }
                .accessibilityElement(children: .combine)
                KeyValueTable(rows: serviceRows)
            }
        }
    }

    /// The version and protocol of a running service, the active runs and the app version.
    private var serviceRows: [KeyValueRow] {
        var rows: [KeyValueRow] = []
        if case .running(let daemonVersion, let protocolVersion) = model.service {
            rows.append(KeyValueRow(key: "Version", value: daemonVersion))
            rows.append(KeyValueRow(key: "Protocol", value: "\(protocolVersion)"))
        }
        rows.append(KeyValueRow(key: "Active runs", value: "\(model.activeRunCount)"))
        rows.append(KeyValueRow(key: "App", value: model.appVersion))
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

    private var serviceTone: Color {
        switch model.service {
        case .running: return Color.av.stateRunning
        case .unreachable: return Color.av.degraded
        case .starting, .building: return Color.av.relaxed
        }
    }

    // MARK: Base image

    private var baseImageCard: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if let state = baseState {
                    BaseStateLabel(
                        state: state,
                        version: model.baseImage.flatMap { $0.version > 0 ? "v\($0.version)" : nil }
                    )
                } else if let status = baseImageStatus, let base = model.baseImage {
                    ImageStatusBadge(status, version: base.version > 0 ? "v\(base.version)" : nil)
                }
                Text(baseImageSentence)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
                if !baseImageRows.isEmpty { KeyValueTable(rows: baseImageRows) }
                if let action = baseImageAction {
                    Button(action) { open(.images) }.buttonStyle(.secondaryPill)
                }
            }
        }
    }

    /// What the image list holds about the base image: its size, when it was built and the
    /// project images made from it.
    private var baseImageRows: [KeyValueRow] {
        if case .unreachable = model.service { return [] }
        guard let base = model.baseImage, base.status != .missing else { return [] }
        var rows: [KeyValueRow] = []
        if let size = base.sizeBytes {
            rows.append(KeyValueRow(key: "Size", value: Formatting.byteSize(size)))
        }
        if let built = base.builtAt {
            let age = now().timeIntervalSince(Formatting.date(from: built))
            rows.append(KeyValueRow(key: "Built", value: RunRowText.age(age)))
        }
        rows.append(KeyValueRow(key: "Project images", value: "\(model.projectImages.count)"))
        return rows
    }

    /// The base image's state of ruling K2, the same as the Images page shows. Nil while the
    /// service is unreachable or when the daemon did not judge it.
    private var baseState: BaseImageState? {
        if case .unreachable = model.service { return nil }
        return model.baseState
    }

    private var baseImageStatus: ImageStatus? {
        if case .unreachable = model.service { return nil }
        if model.isBuilding { return .building }
        switch model.baseImage?.status {
        case .ready: return .ready
        case .building: return .building
        case .outdated: return .outdated
        case .buildFailed: return .buildFailed
        case .missing: return .missing
        case .inUse: return .inUse
        case nil: return nil
        }
    }

    private var baseImageSentence: String {
        if case .unreachable = model.service {
            return "The state of the base image is not known while the service is unreachable."
        }
        guard let base = model.baseImage else {
            if model.isBuilding { return "Building." }
            return "The base image state has not arrived yet."
        }
        if let state = baseState {
            switch state {
            case .current:
                var parts = ["Up to date, version \(base.version)"]
                if let size = base.sizeBytes { parts.append(Formatting.byteSize(size)) }
                return parts.joined(separator: ", ")
            case .outOfDate: return "Out of date, version \(base.version). A rebuild is advised."
            case .missing: return "Not built. A run needs the base image."
            case .building:
                return model.automaticBuildReason.map(BaseBuildText.automatic) ?? "Building."
            }
        }
        switch base.status {
        case .ready, .inUse:
            var parts = ["Ready, version \(base.version)"]
            if let size = base.sizeBytes { parts.append(Formatting.byteSize(size)) }
            return parts.joined(separator: ", ")
        case .building: return "Building."
        case .outdated: return "Outdated, version \(base.version). A rebuild is advised."
        case .buildFailed: return "The last build failed."
        case .missing: return "Not built yet. A run needs the base image."
        }
    }

    private var baseImageAction: String? {
        if case .unreachable = model.service { return nil }
        guard let base = model.baseImage else { return nil }
        switch baseState {
        case .missing: return "Build the base image on the Images page"
        case .outOfDate: return "Rebuild the base image on the Images page"
        case .building: return "Follow the build on the Images page"
        case .current: return nil
        case nil: break
        }
        switch base.status {
        case .missing, .buildFailed: return "Build the base image on the Images page"
        case .outdated: return "Rebuild the base image on the Images page"
        case .ready, .inUse, .building: return nil
        }
    }

    // MARK: Runs

    /// The name from the bundled agent catalog (premium plan F6b), as the Runs page shows it.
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
        SectionCard("Start a run") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text("Open a terminal in a project folder and type:")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
                HStack(spacing: Tokens.Spacing.s) {
                    // The command in a framed mono field, the copy pill beside it.
                    Text(model.displayCommand)
                        .avStyle("mono")
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, Tokens.Spacing.s)
                        .padding(.vertical, Tokens.Spacing.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color.av.bgRaised,
                            in: RoundedRectangle(
                                cornerRadius: Tokens.Radius.row, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                                .strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder)
                        )
                    Button {
                        let board = NSPasteboard.general
                        board.clearContents()
                        board.setString(model.displayCommand, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.secondaryPill)
                    .fixedSize()
                    .accessibilityLabel("Copy the command")
                }
            }
        }
    }
}
