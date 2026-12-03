import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The detail of the selected run (S11): the tabs Timeline, Network and Info (Info selected),
/// and the actions that work in the preview.
struct RunDetailPane: View {
    let run: RunSummary
    let duration: String?
    var chip: RunChangeChip = .none
    /// The daemon's event calls for the Timeline and Network tabs; nil shows a short note.
    var eventsClient: (any EventsClient)?
    @State private var tab: RunDetailTab = .info
    var onReview: () -> Void = {}
    let onStop: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(RunsRowMapper.agentName(run.agentId))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                StatusPill(state: state, agent: RunsRowMapper.agentColor(run.agentId))
                Spacer(minLength: Tokens.Spacing.s)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .foregroundStyle(Color.av.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close details")
            }

            PillTabBar(
                tabs: RunDetailTab.allCases.map {
                    PillTab(id: $0, title: $0.rawValue, symbol: symbol(for: $0))
                },
                selection: $tab)

            switch tab {
            case .info: RunInfoTab(run: run, duration: duration, chip: chip)
            case .timeline:
                if let eventsClient {
                    RunTimelineTab(run: run, client: eventsClient).id(run.id)
                } else {
                    RunTabPlaceholder()
                }
            case .network:
                if let eventsClient {
                    RunNetworkTab(run: run, client: eventsClient).id(run.id)
                } else {
                    RunTabPlaceholder()
                }
            }

            Spacer(minLength: 0)

            actions
        }
        .padding(Tokens.Spacing.m)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    private func symbol(for tab: RunDetailTab) -> String {
        Tokens.Icons.runTabs.first { $0.item == tab.rawValue }?.symbol ?? "circle"
    }

    private var state: AviaryDesignSystem.RunState {
        AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
    }

    private var actions: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if Formatting.isActive(run.state) {
                Button("Stop", role: .destructive, action: onStop)
            }
            if RunsRowMapper.hasChanges(chip) {
                // Ruling H27: "Review changes" opens the Review window of this run.
                Button("Review changes", action: onReview)
                    .accessibilityLabel("Review changes of this run")
            }
            if RunsFolder.exists(run.outputFolder) {
                Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
            }
            Button("Copy Run ID") { RunsFolder.copy(run.id) }
        }
        .controlSize(.small)
    }
}
