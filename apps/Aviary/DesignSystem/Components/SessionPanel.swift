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

/// The model row of the session panel's top block: the name as shown, the picker behind it
/// when the model can be set, and the factor of its price against the agent's cheapest model
/// when the agent gives prices.
public struct SessionTopModel {
    public let name: String
    public let picker: SettingsPicker?
    public let costFactor: Double?
    /// The full text behind the name, such as the model's id, shown as the help text; nil
    /// shows the name itself.
    public let help: String?
    /// The model as a step among the agent's models, cheapest first (owner's request, 6
    /// December 2026): drawn as the effort is, with the picker behind it. Nil keeps the menu.
    public let ladder: SessionTopEffort?

    public init(
        name: String, picker: SettingsPicker? = nil, costFactor: Double? = nil,
        help: String? = nil, ladder: SessionTopEffort? = nil
    ) {
        self.name = name
        self.picker = picker
        self.costFactor = costFactor
        self.help = help
        self.ladder = ladder
    }
}

/// The effort row of the session panel's top block: the step of the run's effort among the
/// agent's levels (nil for Default: no step is filled), the number of levels, the word shown
/// beside the bar, and the picker behind it.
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

/// The top block of the session panel (ruling G11), always in view, in one card: the model
/// with its cost mark, the context meter and the effort as a level bar. A view under the model
/// (`modelFooter`) may say where the model list came from.
public struct SessionTopCard<ModelFooter: View>: View {
    let model: SessionTopModel
    let meter: ContextMeter
    let effort: SessionTopEffort?
    /// The context size as steps (owner's request, 6 December 2026); nil draws no row.
    let contextSize: SessionTopEffort?
    let note: String?
    let isBusy: Bool
    let modelFooter: ModelFooter

    public init(
        model: SessionTopModel, meter: ContextMeter, effort: SessionTopEffort?,
        contextSize: SessionTopEffort? = nil, note: String? = nil, isBusy: Bool = false,
        @ViewBuilder modelFooter: () -> ModelFooter
    ) {
        self.model = model
        self.meter = meter
        self.effort = effort
        self.contextSize = contextSize
        self.note = note
        self.isBusy = isBusy
        self.modelFooter = modelFooter()
    }

    public var body: some View {
        // Owner's requests, 6 December 2026: the context meter first, then the model, the
        // effort and the context size, each a menu with five steps.
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            meter
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                modelRow
                modelFooter
            }
            if let effort { ladderRow("Effort", effort) }
            if let contextSize { ladderRow("Context size", contextSize) }
            if let note {
                Text(verbatim: note)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .pageCard()
        .accessibilityElement(children: .contain)
    }

    private func key(_ text: String) -> some View {
        Text(text)
            .avTextStyle("bodyStrong")
            .foregroundStyle(Color.av.textPrimary)
            // Task G-1: the key keeps its one line; the value beside it gives way.
            .fixedSize()
    }

    @ViewBuilder private var modelRow: some View {
        if let ladder = model.ladder {
            modelLadderRow(ladder)
        } else {
            modelMenuRow
        }
    }

    private var modelMenuRow: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.s) {
            key("Model")
            Spacer(minLength: Tokens.Spacing.s)
            if let factor = model.costFactor { ModelCostMark(factor: factor) }
            if let picker = model.picker {
                // Task G-1: the label never grows past its token, so the panel keeps its width.
                SettingsMenu("Model", picker: picker, disabled: isBusy) {
                    Text(verbatim: model.name)
                        .font(Font.av(Tokens.textStyle("body")))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: Tokens.Panel.valueMaxWidth, alignment: .trailing)
                }
                .help(model.help ?? model.name)
            } else {
                Text(verbatim: model.name)
                    .avTextStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: Tokens.Panel.valueMaxWidth, alignment: .trailing)
                    .help(model.help ?? model.name)
                    .accessibilityLabel("Model")
                    .accessibilityValue(model.name)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// The model's full name beside the key, never cut to a letter, with its steps by price
    /// inside the same menu box, as the effort shows its own (owner's requests, 6 December
    /// 2026). When the box does not fit beside the key it sits under it.
    private func modelLadderRow(_ ladder: SessionTopEffort) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Tokens.Spacing.s) {
                key("Model")
                Spacer(minLength: Tokens.Spacing.s)
                modelValue(ladder)
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                key("Model")
                modelValue(ladder)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(model.help ?? model.name)
    }

    @ViewBuilder private func modelValue(_ ladder: SessionTopEffort) -> some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.s) {
            if let factor = model.costFactor { ModelCostMark(factor: factor) }
            if let picker = ladder.picker {
                SettingsMenu("Model", picker: picker, disabled: isBusy) { modelSteps(ladder) }
            } else {
                modelSteps(ladder)
            }
        }
    }

    private func modelSteps(_ ladder: SessionTopEffort) -> some View {
        menuValue(level: ladder.level, count: ladder.count, word: model.name)
            .accessibilityLabel("Model")
            .accessibilityValue(model.name)
    }

    /// The steps and the word of a menu box. The word has one fixed width, so the Model,
    /// Effort and Context size boxes are all the same size (owner's request, 6 December 2026).
    private func menuValue(level: Int?, count: Int, word: String) -> some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.s) {
            Group {
                if let level {
                    EffortBar(level: level, count: count)
                } else {
                    EmptyEffortBar(count: count, label: nil)
                }
            }
            .fixedSize()
            Text(verbatim: word)
                .avTextStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: Tokens.Panel.menuWordWidth, alignment: .trailing)
        }
    }

    /// The key and the effort beside it; when the steps and the word do not fit beside the key
    /// in the panel's column, the effort sits under the key, so the row never makes the panel
    /// wider than its column.
    private func ladderRow(_ title: String, _ effort: SessionTopEffort) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Tokens.Spacing.s) {
                key(title)
                Spacer(minLength: Tokens.Spacing.s)
                effortValue(title, effort)
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                key(title)
                effortValue(title, effort)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func effortValue(_ title: String, _ effort: SessionTopEffort)
        -> some View
    {
        if let picker = effort.picker {
            SettingsMenu(title, picker: picker, disabled: isBusy) { bar(effort) }
        } else {
            bar(effort)
        }
    }

    /// The steps and the word, as wide as every other menu box of the card.
    private func bar(_ effort: SessionTopEffort) -> some View {
        menuValue(level: effort.level, count: effort.count, word: effort.word)
            .accessibilityElement(children: .combine)
    }
}

extension SessionTopCard where ModelFooter == EmptyView {
    public init(
        model: SessionTopModel, meter: ContextMeter, effort: SessionTopEffort?,
        contextSize: SessionTopEffort? = nil, note: String? = nil, isBusy: Bool = false
    ) {
        self.init(
            model: model, meter: meter, effort: effort, contextSize: contextSize, note: note,
            isBusy: isBusy
        ) { EmptyView() }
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
            SessionTopCard(
                model: SessionTopModel(name: "Opus 5.5", costFactor: 5),
                meter: ContextMeter(fraction: 0.06, detail: "12.4K of 200K tokens", percent: "6%"),
                effort: SessionTopEffort(level: 2, count: 5, word: "high"))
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
