import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Review page of the sidebar: the runs that have a change set, newest first. A row opens the
/// Review window of that run, as the chip of the Runs page does.
struct ReviewPage: View {
    let model: AppModel
    @State private var list: ReviewListModel
    private let now: () -> Date
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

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
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: "Review")
            content
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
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

    @ViewBuilder private var content: some View {
        if list.items.isEmpty {
            EmptyState(message: Text(Self.emptyMessage))
        } else {
            ScrollView {
                VStack(spacing: Tokens.Spacing.s) {
                    ForEach(list.items) { item in
                        row(item)
                    }
                }
            }
        }
    }

    static let emptyMessage = "No run has changes to review."

    private func row(_ item: ReviewListItem) -> some View {
        Button {
            openWindow(id: ReviewWindowID.scene, value: item.run.id)
        } label: {
            HStack(spacing: Tokens.Spacing.m) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(item.projectName)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                    Text(endedText(item))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                Spacer(minLength: Tokens.Spacing.m)
                Text(item.countText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                HStack(spacing: Tokens.Spacing.xs) {
                    if let symbol = status(item).symbol { Image(systemName: symbol) }
                    Text(item.state.title)
                }
                .avStyle("caption")
                .foregroundStyle(status(item).usesAccent ? Color.av.accent : Color.av.textSecondary)
            }
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(item.projectName), \(item.countText), \(item.state.title). Open the review.")
    }

    private func status(_ item: ReviewListItem) -> AviaryDesignSystem.ChangeStatus {
        AviaryDesignSystem.ChangeStatus(rawValue: item.state.rawValue) ?? .none
    }

    private func endedText(_ item: ReviewListItem) -> String {
        guard let ended = item.endedAt else { return "Not ended" }
        return "Ended " + Formatting.duration(now().timeIntervalSince(ended)) + " ago"
    }
}
