import SwiftUI

/// The session panel of a run: a meter of the model's window, then two groups of key and value
/// rows, "Agent" and "Host". It knows no agent; the caller gives it the text to show.
public struct SessionPanel: View {
    let meter: ContextMeter
    let agentRows: [KeyValueRow]
    let hostRows: [KeyValueRow]
    /// One sentence under the Agent group; nil hides it.
    let agentNote: String?

    public init(
        meter: ContextMeter, agentRows: [KeyValueRow], hostRows: [KeyValueRow],
        agentNote: String? = nil
    ) {
        self.meter = meter
        self.agentRows = agentRows
        self.hostRows = hostRows
        self.agentNote = agentNote
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            meter
            group("Agent", rows: agentRows, note: agentNote)
            group("Host", rows: hostRows, note: nil)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func group(_ title: String, rows: [KeyValueRow], note: String?) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title)
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                        Text(row.key)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textSecondary)
                        Spacer(minLength: Tokens.Spacing.s)
                        Text(verbatim: row.value)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if let note {
                Text(note)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .padding(.top, Tokens.Spacing.xs)
            }
        }
    }
}

/// The effort of a subagent row: the step of the run's effort among the
/// agent's levels (nil for Default: no step is filled), the number of levels, the word shown
/// beside the bar, and the picker behind it (none in the session panel any more).
public struct SessionTopEffort {
    public let level: Int?
    public let count: Int
    public let word: String
    public let picker: SettingsPicker?

    /// The word beside the bar is the effort's own; the model's name stands in the Model row
    /// (owner's request, 6 December 2026).
    public init(level: Int?, count: Int, word: String, picker: SettingsPicker? = nil) {
        self.level = level
        self.count = count
        self.word = word
        self.picker = picker
    }
}

/// The effort bar with no step filled: the agent's own default, whose step the definition does
/// not name. It reads the sizes of `EffortBar`, so the two line up.
struct EmptyEffortBar: View {
    let count: Int
    let label: String?

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: EffortBarMetrics.stepSpacing) {
                ForEach(0..<EffortBar.steps(count), id: \.self) { _ in
                    Capsule()
                        .fill(Color.av.named(EffortBarMetrics.dimToken))
                        .frame(
                            width: EffortBarMetrics.stepWidth, height: EffortBarMetrics.stepHeight)
                }
            }
            .fixedSize()
            if let label {
                Text(label)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "Not set")
    }
}

#Preview("SessionPanel · Dark") {
    PreviewPanel(scheme: .dark) { SessionPanelGallery() }
}

#Preview("SessionPanel · Light") {
    PreviewPanel(scheme: .light) { SessionPanelGallery() }
}

private struct SessionPanelGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            SessionPanel(
                meter: ContextMeter(fraction: nil, detail: nil, percent: nil),
                agentRows: [KeyValueRow(key: "Model", value: "Not reported")],
                hostRows: [KeyValueRow(key: "Requests", value: "12")],
                agentNote: "The agent's own numbers arrive with a later version."
            )
        }
        .frame(width: 260)
    }
}

/// One subagent of the session panel's Subagents group (owner's request, 6 December 2026): its
/// name, then the effort bar and the model small beside it, as the top block draws them.
public struct SubagentPanelRow: View {
    let name: String
    let detail: String?
    let isRunning: Bool
    let effort: SessionTopEffort?
    let model: String?

    public init(
        name: String, detail: String?, isRunning: Bool, effort: SessionTopEffort?, model: String?
    ) {
        self.name = name
        self.detail = detail
        self.isRunning = isRunning
        self.effort = effort
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.xs) {
                Circle()
                    .fill(isRunning ? Color.av.accent : Color.av.textTertiary)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(alignment: .center, spacing: Tokens.Spacing.s) {
                if let effort {
                    Group {
                        if let level = effort.level {
                            EffortBar(level: level, count: effort.count, label: effort.word)
                        } else {
                            EmptyEffortBar(count: effort.count, label: effort.word)
                        }
                    }
                    .frame(maxWidth: Tokens.Panel.effortMaxWidth, alignment: .leading)
                }
                if let model {
                    Text(verbatim: model)
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 6 + Tokens.Spacing.xs)
        }
        .help(detail ?? name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        var parts: [String] = [name, isRunning ? "running" : "done"]
        if let model { parts.append("model " + model) }
        if let effort { parts.append("effort " + effort.word) }
        return parts.joined(separator: ", ")
    }
}
