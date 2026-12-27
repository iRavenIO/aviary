import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Containers tab of a run: the run's containers grouped by Compose
/// project with their actions on the left, and the log of the chosen one on the right. Every
/// text from the run's VM is shown as plain text.
struct RunContainersTab: View {
    @Environment(\.closedKeys) private var closed
    @State private var model: RunContainersModel
    let runActive: Bool
    let now: Date

    init(model: RunContainersModel, runActive: Bool, now: Date) {
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.now = now
    }

    var body: some View {
        if let lock = closed.off(.containers) {
            ClosedValue(lock.value, note: lock.by)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            open
        }
    }

    private var open: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear { model.show() }
            .onDisappear { model.hide() }
            .onChange(of: runActive) { model.setRunActive(runActive) }
            .alert(
                removeTitle, isPresented: removeShown, presenting: model.removalAsked
            ) { _ in
                Button("Remove container", role: .destructive) {
                    Task { await model.confirmRemoval() }
                }
                Button("Cancel", role: .cancel) { model.cancelRemoval() }
            } message: { _ in
                Text("The container is stopped and removed in the run's VM.")
            }
    }

    @ViewBuilder private var content: some View {
        // The app decides from the run's state; the daemon's error stays for real failures.
        if !runActive && model.containers.isEmpty {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.containers.symbol, title: "The run is not running",
                line: RunContainersText.notRunning)
        } else if model.supported == false {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.containers.symbol, title: "No containers in this run",
                line: RunContainersText.unsupported)
        } else if !model.hasLoaded {
            LoadingStateView(sentence: RunContainersText.loading, shape: .rows(4))
        } else if let error = model.errorText, model.containers.isEmpty {
            ProblemStateView(
                .failed, title: "The containers could not be read", message: error,
                kept: "They were not changed.", actionTitle: "Try again",
                action: { Task { await model.refresh() } }
            )
            .fillsPage()
        } else if model.containers.isEmpty {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.containers.symbol, title: "No containers yet",
                line: RunContainersText.noneYet)
        } else {
            GeometryReader { proxy in
                if proxy.size.width >= RunTabMetrics.twoColumnsFrom {
                    HStack(alignment: .top, spacing: Tokens.Spacing.l) {
                        list.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        Rectangle().fill(Color.av.separator).frame(width: 1)
                        ContainerLogPane(model: model)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                } else {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                        list.frame(maxHeight: .infinity, alignment: .top)
                        Rectangle().fill(Color.av.separator).frame(height: 1)
                        ContainerLogPane(model: model)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
    }

    // MARK: The list

    private var list: some View {
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                if let error = model.actionError ?? model.errorText {
                    ResultLine(text: error, tone: .failure)
                }
                ForEach(model.groups) { group in
                    VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                        Text(verbatim: group.title)
                            .avStyle("section")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.rows, id: \.id) { row in
                            ContainerRowView(
                                row: row, now: now, selected: row.id == model.selectedId,
                                busy: model.busy.contains(row.id), canAct: model.canAct,
                                onSelect: { Task { await model.select(row.id) } },
                                onAction: { action in
                                    Task { await model.perform(action, on: row.id) }
                                })
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var removeTitle: String {
        RunContainersText.removeQuestion(name: model.removalAsked?.name ?? "")
    }

    private var removeShown: Binding<Bool> {
        Binding(
            get: { model.removalAsked != nil },
            set: { if !$0 { model.cancelRemoval() } })
    }
}

/// One container: name, image, state, ports, uptime and its buttons. A click or Return on the part
/// with the words opens its log; the buttons stand under it.
private struct ContainerRowView: View {
    let row: ContainerRow
    let now: Date
    let selected: Bool
    let busy: Bool
    let canAct: Bool
    let onSelect: () -> Void
    let onAction: (ContainerActionKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onSelect) { words }
                .buttonStyle(TabRowButtonStyle())
                .accessibilityLabel(spoken)
                .accessibilityHint("Shows its log")
                .accessibilityAddTraits(selected ? .isSelected : [])
            HStack(alignment: .top, spacing: Tokens.Spacing.s) {
                buttons
                Spacer(minLength: 0)
                more
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .padding(.bottom, Tokens.Spacing.m)
        }
        .background(selected ? Color.av.chosen : Color.av.bgCard)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.av.separator, lineWidth: 1) }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: row.name)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                ContainerStateChip(row: row)
            }
            Text(verbatim: row.image)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !details.isEmpty { TabNote(details) }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var details: String {
        [row.ports, RunContainersText.uptime(row, now: now)]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
    }

    private var spoken: String {
        [row.name, RunContainersText.state(row), row.image, details]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var buttons: some View {
        TabFlow(spacing: Tokens.Spacing.xs, lineSpacing: Tokens.Spacing.xs) {
            if row.state == .running {
                button("Stop", .stop)
                button("Restart", .restart)
            } else {
                button("Start", .start)
            }
        }
    }

    /// The actions that are rare: Remove, which asks before it does anything.
    private var more: some View {
        Menu {
            Button("Remove\u{2026}", role: .destructive) { onAction(.remove) }
                .disabled(!canAct || busy)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(RoundMenuStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions of \(row.name)")
    }

    private func button(_ title: String, _ action: ContainerActionKind) -> some View {
        Button(title) { onAction(action) }
            .buttonStyle(.secondaryPill(busy: busy))
            .disabled(!canAct || busy)
            .accessibilityLabel("\(title) \(row.name)")
    }
}

/// The state of a container: an icon in its colour and the word in the colour of text.
private struct ContainerStateChip: View {
    let row: ContainerRow

    var body: some View {
        let look = look
        StateBadge(RunContainersText.state(row), tone: look.color, symbol: look.symbol)
    }

    private var look: (symbol: String, color: Color) {
        switch row.state {
        case .running: (Tokens.Icons.State.running.symbol, Color.av.stateRunning)
        case .created: (Tokens.Icons.State.starting.symbol, Color.av.textSecondary)
        case .exited:
            row.exitCode > 0
                ? (Tokens.Icons.State.failed.symbol, Color.av.stateFailed)
                : (Tokens.Icons.State.done.symbol, Color.av.stateCompleted)
        }
    }
}

/// The log of the chosen container, with search and Follow. Read again with the list.
private struct ContainerLogPane: View {
    @Bindable var model: RunContainersModel
    private let bottom = "log-end"

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let row = model.selected {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(verbatim: "Log of \(row.name)")
                        .avStyle("cardTitle")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: Tokens.Spacing.s)
                    Toggle("Follow", isOn: $model.isFollowing)
                        .toggleStyle(.aviary)
                        .avStyle("body")
                        .fixedSize()
                        .help("Keeps the newest line in sight")
                }
                EventSearchField(prompt: "Search the log…", text: $model.searchText)
                if model.logMissed {
                    TabNote(RunContainersText.missed)
                }
                if !model.logText.isEmpty, model.shownLog.isEmpty {
                    ProblemStateView.nothingFound(model.searchText) { model.searchText = "" }
                        .fillsPage()
                } else {
                    logBody
                }
            } else {
                TabEmptyState(
                    symbol: "text.alignleft", title: "No log is open",
                    line: RunContainersText.pickLog)
            }
        }
    }

    private var logBody: some View {
        ScrollViewReader { proxy in
            AvScroll {
                VStack(alignment: .leading, spacing: 0) {
                    Text(
                        verbatim: model.logText.isEmpty
                            ? RunContainersText.emptyLog : model.shownLog
                    )
                    .avStyle("mono")
                    .foregroundStyle(
                        model.logText.isEmpty ? Color.av.textSecondary : Color.av.textPrimary
                    )
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    Color.clear.frame(height: 1).id(bottom)
                }
                .padding(Tokens.Spacing.m)
            }
            .background(
                Color.av.bgCard,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
            )
            .onChange(of: model.logText) {
                if model.isFollowing { proxy.scrollTo(bottom, anchor: .bottom) }
            }
            .onChange(of: model.isFollowing) {
                if model.isFollowing { proxy.scrollTo(bottom, anchor: .bottom) }
            }
        }
    }
}
