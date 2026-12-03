import AviaryAppCore
import AviaryDesignSystem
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

    private struct FilterKey: Hashable {
        let range: TraceTimeRange?
        let writes: Int
        let loaded: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            TraceRangeLine(range: range, onShowAll: onShowAll)
            content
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
        .task(id: liveMarker) {
            await model?.sync(liveMarker: liveMarker, endedTurns: endedTurns)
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
                Text(verbatim: text)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Loading the changes of this run...")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await model?.show(endedTurns: endedTurns, liveMarker: liveMarker) }
    }
}
