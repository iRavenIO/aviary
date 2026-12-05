import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Review page of the sidebar (ruling G4): the numbers first, then the runs that have a change
/// set, newest first, in one card. A row opens the Review window of that run, as the chip of the
/// Runs page does.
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
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            page.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { page }
        }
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

    private var page: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Review", subtitle: Self.subtitle)
                .padding(.bottom, Tokens.Spacing.s)
            if list.items.isEmpty && !list.loaded {
                LoadingStateView(sentence: Self.loadingSentence).pageCard()
            } else if list.items.isEmpty {
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass", tint: .violet,
                    title: "Runs with changes", message: Self.emptyMessage
                )
                .pageCard()
            } else {
                StatTileRow(tiles)
                SectionCard("Runs with changes") {
                    VStack(spacing: Tokens.Spacing.xs) {
                        ForEach(list.items, id: \.id) { item in row(item) }
                    }
                }
            }
        }
        .pageColumn()
    }

    static let subtitle =
        "The changes runs made to a copy of your project. Open one to apply or discard it."

    /// The numbers first (ruling G4): runs whose set still waits, the changes in them, and sets decided.
    private var tiles: [StatTileItem] {
        let waiting = list.items.filter { $0.state == .pending || $0.state == .partial }
        let changes = waiting.reduce(0) { $0 + $1.changeCount }
        let decided = list.items.count - waiting.count
        return [
            StatTileItem(
                "Runs waiting", value: "\(waiting.count)",
                tone: waiting.isEmpty ? nil : Color.av.accentChart),
            StatTileItem("Changes waiting", value: "\(changes)"),
            StatTileItem("Decided", value: "\(decided)"),
        ]
    }

    static let emptyMessage = "No run has changes to review."
    static let loadingSentence = "Reading the runs with changes."

    private func row(_ item: ReviewListItem) -> some View {
        Button {
            openWindow(id: ReviewWindowID.scene, value: item.run.id)
        } label: {
            HStack(spacing: Tokens.Spacing.m) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(item.projectName)
                        .avStyle("bodyStrong")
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
            .rowCardFrame()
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
