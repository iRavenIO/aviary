import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The subagents of a run under the chart: one row per `Agent`
/// call with its model, state and request count. Opening a row shows the "Now" card of the
/// subagent's newest request. A request that two calls could own is marked "shared window".
struct ContextSubagentsView: View {
    let calls: [SubagentCall]
    let events: [Event]
    @State private var open: Set<Int>

    init(calls: [SubagentCall], events: [Event], initiallyOpen: Set<Int> = []) {
        self.calls = calls
        self.events = events
        _open = State(initialValue: initiallyOpen)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(calls) { call in
                VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                    Button {
                        if open.contains(call.id) {
                            open.remove(call.id)
                        } else {
                            open.insert(call.id)
                        }
                    } label: {
                        header(call)
                    }
                    .buttonStyle(ContextRowButtonStyle())
                    .accessibilityValue(open.contains(call.id) ? "Open" : "Closed")
                    if open.contains(call.id) { card(call) }
                }
                if call.id != calls.last?.id { Divider().overlay(Color.av.separator) }
            }
        }
    }

    /// The name and the state, with the model and the requests between them, or under the name
    /// where the row has no room for all four.
    private func header(_ call: SubagentCall) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.s) {
                chevron(call)
                name(call)
                Spacer(minLength: Tokens.Spacing.l)
                facts(call)
                state(call)
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                HStack(spacing: Tokens.Spacing.s) {
                    chevron(call)
                    name(call)
                    Spacer(minLength: Tokens.Spacing.s)
                    state(call)
                }
                VStack(alignment: .leading, spacing: 0) { facts(call) }
                    .padding(.leading, Tokens.Spacing.m + Tokens.Spacing.s)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func chevron(_ call: SubagentCall) -> some View {
        Image(systemName: open.contains(call.id) ? "chevron.down" : "chevron.right")
            .font(.av(symbol: Tokens.SymbolSize.small))
            .foregroundStyle(Color.av.textSecondary)
            .frame(width: Tokens.Spacing.m)
            .accessibilityHidden(true)
    }

    private func name(_ call: SubagentCall) -> some View {
        Text(verbatim: call.row.name)
            .avStyle("bodyStrong")
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(call.row.name)
    }

    /// The data says only whether a subagent still works, not whether it failed.
    private func state(_ call: SubagentCall) -> some View {
        StateBadge(
            call.row.isRunning ? "Running" : "Done",
            tone: call.row.isRunning ? Color.av.stateRunning : Color.av.stateCompleted,
            symbol: (call.row.isRunning ? Tokens.Icons.State.running : .done).symbol)
    }

    @ViewBuilder private func facts(_ call: SubagentCall) -> some View {
        if let model = call.row.model {
            Text(verbatim: model)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        Text(verbatim: requests(call))
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
    }

    private func requests(_ call: SubagentCall) -> String {
        var text = "\(call.requestCount) request" + (call.requestCount == 1 ? "" : "s")
        if call.hasShared { text += ", " + SubagentLinks.sharedWindow }
        return text
    }

    @ViewBuilder
    private func card(_ call: SubagentCall) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let detail = call.row.detail {
                Text(verbatim: detail)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            if let series = SubagentLinks.nowSeries(call: call, events: events) {
                ContextNowMeter(series: series)
                if let parts = series.parts {
                    ContextOverheadLine(overhead: parts.overhead)
                    ContextPartsList(parts: parts)
                    Text(ContextTabText.estimated)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            } else {
                Text("No request of this subagent carries a size yet.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        // Set in under the name of its row, with no ground of its own: the card is around it.
        .padding(.leading, Tokens.Spacing.xl)
        .padding(.bottom, Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
