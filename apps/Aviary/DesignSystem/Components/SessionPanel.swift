import AppKit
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
                .font(Font.av(Tokens.textStyle("cardTitle")))
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Tokens.Spacing.s) {
                ForEach(rows) { row in PanelValueRow(key: row.key, value: row.value) }
            }
            if let note {
                Text(note)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Tokens.Spacing.xs)
            }
        }
    }
}

/// One row of the panel at the right of a run: the name, quiet, and its value at the right edge.
/// A value that does not fit, such as a path, is shortened in the middle. It shows in full on
/// hover, and "Copy" in its menu, also for VoiceOver, takes the full value.
public struct PanelValueRow: View {
    let key: String
    let value: String
    /// A smaller line under the row.
    let detail: String?
    /// The full value, which "Copy" takes; the value itself when nil.
    let full: String?
    /// A sentence about the value, on hover under the full value.
    let note: String?
    /// How many lines the value may take.
    let lines: Int
    /// False for a word such as "Not known" that stands in the place of a value: it is quiet.
    let isKnown: Bool
    /// True until the value can be known: a quiet mark stands in its place.
    let isLoading: Bool

    public init(
        key: String, value: String, detail: String? = nil, full: String? = nil,
        note: String? = nil, lines: Int = 1, isKnown: Bool = true,
        isLoading: Bool = false
    ) {
        self.isLoading = isLoading
        self.isKnown = isKnown
        self.note = note
        self.key = key
        self.value = value
        self.detail = detail
        self.full = full
        self.lines = lines
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: ComponentMetrics.tightPadding) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: key)
                    .avTextStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: Tokens.Spacing.s)
                if isLoading {
                    LoadingMark()
                } else {
                    Text(verbatim: value)
                        .avTextStyle("body")
                        .monospacedDigit()
                        .foregroundStyle(isKnown ? Color.av.textPrimary : Color.av.textTertiary)
                        .lineLimit(lines)
                        // A name is never cut in its middle.
                        .truncationMode(.tail)
                        .multilineTextAlignment(.trailing)
                }
            }
            if let detail {
                Text(verbatim: detail)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .contentShape(Rectangle())
        .help(Self.joined([isLoading ? nil : full ?? value, note], by: "\n"))
        .contextMenu { if !isLoading { Button("Copy", action: copy) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(key)
        .accessibilityValue(
            Self.joined([isLoading ? LoadingMark.word : value, detail, full, note], by: ", ")
        )
        .accessibilityAction(named: "Copy", copy)
    }

    /// What is there, each text once.
    nonisolated static func joined(_ texts: [String?], by separator: String) -> String {
        var parts: [String] = []
        for case let text? in texts where !parts.contains(text) { parts.append(text) }
        return parts.joined(separator: separator)
    }

    private func copy() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(full ?? value, forType: .string)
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

    /// The word beside the bar is the effort's own; the model's name stands in the Model row.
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
                    EffortStep(filled: false)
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
                agentRows: [KeyValueRow(key: "Model", value: "Not known")],
                hostRows: [KeyValueRow(key: "Requests", value: "12")],
                agentNote: "The agent's own numbers arrive with a later version."
            )
        }
        .frame(width: 260)
    }
}

/// One subagent of the session panel's Subagents group: its
/// name, then the effort bar and the model small beside it, as the top block draws them.
public struct SubagentPanelRow: View {
    static let iconWidth = Tokens.Spacing.l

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
            HStack(spacing: Tokens.Spacing.s) {
                LineIcon((isRunning ? Tokens.Icons.State.running : .done).symbol)
                    .foregroundStyle(isRunning ? Color.av.stateRunning : Color.av.stateCompleted)
                    .frame(width: Self.iconWidth)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Tokens.Spacing.xs)
                Text(isRunning ? "Running" : "Done")
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize()
            }
            if effort != nil || model != nil {
                // Side by side; when a long name does not fit, the model has a line of its own.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: Tokens.Spacing.s) { facts }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) { facts }
                }
                .padding(.leading, Self.iconWidth + Tokens.Spacing.s)
            }
        }
        .help(detail ?? name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
    }

    @ViewBuilder private var facts: some View {
        if let effort {
            if let level = effort.level {
                EffortBar(level: level, count: effort.count, label: effort.word)
            } else {
                EmptyEffortBar(count: effort.count, label: effort.word)
            }
        }
        if let model {
            Text(verbatim: model)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var spoken: String {
        var parts: [String] = [name, isRunning ? "running" : "done"]
        if let model { parts.append("model " + model) }
        if let effort { parts.append("effort " + effort.word) }
        return parts.joined(separator: ", ")
    }
}
