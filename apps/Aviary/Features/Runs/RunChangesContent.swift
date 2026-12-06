import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Changes tab: the Review page's own view over the Review page's own model, for this run.
struct RunChangesContent: View {
    let model: RunChangesTabModel?
    let onLater: () -> Void
    /// The selected range and the file writes of the run: with a range, only files that a tool
    /// call in it touched are listed.
    var range: TraceTimeRange?
    var writes: [FileWrite] = []
    /// The turns that have ended, for the note on the live set.
    var endedTurns: [Int] = []
    /// The newest event that says the daemon stored a live change set (`LiveChanges.liveMarker`):
    /// the set is read again when it changes.
    var liveMarker: Int64?
    var onShowAll: () -> Void = {}
    /// The daemon's file history and the run's events; with a client, each changed file has a
    /// "History" control (rulings E65, E66).
    var history: (any FileHistoryClient)?
    var events: [Event] = []

    @State private var historyModel: FileHistoryModel?

    private struct LiveKey: Hashable {
        let marker: Int64?
        let ended: Int
        let working: Bool
    }

    private var working: Bool { LiveChanges.isWorking(events: events) }

    private struct FilterKey: Hashable {
        let range: TraceTimeRange?
        let writes: Int
        let loaded: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            TraceRangeLine(range: range, onShowAll: onShowAll)
            if let historyModel {
                FileHistoryView(
                    model: historyModel, events: events, onClose: { self.historyModel = nil })
            } else {
                if history != nil, let review = model?.review {
                    HStack {
                        Spacer(minLength: 0)
                        FileHistoryMenu(paths: review.rows.map(\.change.path)) { path in
                            historyModel = FileHistoryModel(
                                runId: model?.runId ?? "", path: path, client: history)
                        }
                        .iconChipFrame()
                    }
                }
                content
            }
        }
        .task(id: FilterKey(range: range, writes: writes.count, loaded: model?.review != nil)) {
            guard let review = model?.review else { return }
            review.pathFilter = nil
            if let range {
                // The time a file was first seen changed decides when the row has it; else a
                // tool call of the range that touched the file.
                review.rowFilter = { LiveChanges.matches(row: $0, range: range, writes: writes) }
            } else {
                review.rowFilter = nil
            }
        }
        // Amendment C68: Apply of the live set follows the agent's turns with no reopening.
        .task(id: LiveKey(marker: liveMarker, ended: endedTurns.count, working: working)) {
            await model?.follow(endedTurns: endedTurns, liveMarker: liveMarker, working: working)
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            if let review = model?.review {
                ReviewView(model: review, title: "", onLater: onLater, compact: true)
                    .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
            } else if let text = model?.unavailableText
                ?? (model == nil ? RunChangesTabText.notAvailable : nil)
            {
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass", tint: .violet, title: "Changes",
                    message: text)
            } else {
                LoadingStateView(sentence: "Loading the changes of this run...")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await model?.show(endedTurns: endedTurns, liveMarker: liveMarker) }
    }
}
