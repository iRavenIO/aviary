import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Containers tab of a run (next version plan, K6): the run's containers grouped by Compose
/// project with their actions on the left, and the log of the chosen one on the right. Every
/// text from the run's VM is shown as plain text.
struct RunContainersTab: View {
    @State private var model: RunContainersModel
    let runActive: Bool
    let now: Date

    init(model: RunContainersModel, runActive: Bool, now: Date) {
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.now = now
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear { model.show() }
            .onDisappear { model.hide() }
            .onChange(of: runActive) { model.setRunActive(runActive) }
            .alert(
                removeTitle, isPresented: removeShown, presenting: model.removalAsked
            ) { _ in
                Button("Remove", role: .destructive) { Task { await model.confirmRemoval() } }
                Button("Cancel", role: .cancel) { model.cancelRemoval() }
            } message: { _ in
                Text("The container is stopped and removed in the run's VM.")
            }
    }

    @ViewBuilder private var content: some View {
        if model.supported == false {
            note(RunContainersText.unsupported)
        } else if !model.hasLoaded {
            note(RunContainersText.loading)
        } else if let error = model.errorText, model.containers.isEmpty {
            note(error)
        } else if model.containers.isEmpty {
            note(RunContainersText.empty, markdown: true)
        } else {
            HStack(alignment: .top, spacing: Tokens.Spacing.m) {
                list
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                Rectangle().fill(Color.av.separator).frame(width: 1)
                ContainerLogPane(model: model)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private func note(_ text: String, markdown: Bool = false) -> some View {
        Group {
            if markdown, let styled = try? AttributedString(markdown: text) {
                Text(styled)
            } else {
                Text(verbatim: text)
            }
        }
        .avStyle("body")
        .foregroundStyle(Color.av.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: The list

    private var list: some View {
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if let error = model.actionError ?? model.errorText {
                    Text(verbatim: error)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.errorWord)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.groups) { group in
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text(verbatim: group.title)
                            .avStyle("bodyStrong")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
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

/// One container: name, image, state chip, ports, uptime and its buttons. A click opens its log.
private struct ContainerRowView: View {
    let row: ContainerRow
    let now: Date
    let selected: Bool
    let busy: Bool
    let canAct: Bool
    let onSelect: () -> Void
    let onAction: (ContainerActionKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: row.name)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Tokens.Spacing.s)
                ContainerStateChip(row: row)
            }
            Text(verbatim: row.image)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: details)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Tokens.Spacing.s)
                buttons
            }
        }
        .padding(Tokens.Spacing.s)
        .background(
            selected ? Color.av.selection : Color.av.bgCard,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
        )
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(Color.av.accent, lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var details: String {
        [row.ports, RunContainersText.uptime(row, now: now)]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if row.state == .running {
                button("Stop", .stop)
                button("Restart", .restart)
            } else {
                button("Start", .start)
            }
            Button("Remove") { onAction(.remove) }
                .buttonStyle(.destructivePill(busy: false))
                .disabled(!canAct || busy)
        }
        .fixedSize()
    }

    private func button(_ title: String, _ action: ContainerActionKind) -> some View {
        Button(title) { onAction(action) }
            .buttonStyle(.chip(selected: false, busy: busy))
            .disabled(!canAct || busy)
    }
}

/// The state of a container as a small chip: green while running, red for a failed exit.
private struct ContainerStateChip: View {
    let row: ContainerRow

    var body: some View {
        Text(verbatim: RunContainersText.state(row))
            .avStyle("badge")
            .foregroundStyle(color)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .fixedSize()
    }

    private var color: Color {
        switch row.state {
        case .running: Color.av.stateRunning
        case .created: Color.av.textSecondary
        case .exited: row.exitCode > 0 ? Color.av.stateFailed : Color.av.stateCompleted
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
                    Text(verbatim: row.name)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Tokens.Spacing.s)
                    Toggle("Follow", isOn: $model.isFollowing)
                        .toggleStyle(.aviary)
                        .avStyle("caption")
                        .fixedSize()
                }
                EventSearchField(prompt: "Search the log…", text: $model.searchText)
                if model.logMissed {
                    Text(RunContainersText.missed)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
                logBody
            } else {
                Text(RunContainersText.pickLog)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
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
                        model.logText.isEmpty ? Color.av.textTertiary : Color.av.textPrimary
                    )
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    Color.clear.frame(height: 1).id(bottom)
                }
                .padding(Tokens.Spacing.s)
            }
            .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .onChange(of: model.logText) {
                if model.isFollowing { proxy.scrollTo(bottom, anchor: .bottom) }
            }
            .onChange(of: model.isFollowing) {
                if model.isFollowing { proxy.scrollTo(bottom, anchor: .bottom) }
            }
        }
    }
}
