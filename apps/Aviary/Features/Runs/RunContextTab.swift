import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Context tab of a run (ruling X1 of `docs/plans/context-plan.md`): Now, Over time, Parts,
/// Suggestions and Settings, top to bottom. Everything above Settings is a pure function of the
/// run's events (`ContextSeries`); the settings are the run's Settings rows, saved through the
/// same `RunSettingsModel` as the Settings tab.
struct RunContextTab: View {
    let events: [Event]
    /// False while the run's events are first read.
    let loaded: Bool
    /// The run's settings; nil with no daemon.
    let settings: RunSettingsModel?
    /// The run's state; nil in a preview with no run.
    var runState: AviaryKit.RunState? = nil
    /// The agent's own compact and clear commands (ruling X6).
    var commands: ContextAgentCommands = .none
    /// The suggestions of the run; nil with no daemon.
    var advice: ContextSuggestionsModel? = nil
    /// Asks the daemon to type the agent's commands (amendment C47); nil with no daemon.
    var sender: ContextCommandSender? = nil
    /// The agent's context files, read when the person asks (ruling S9); nil with no daemon.
    var files: ContextFilesModel? = nil
    /// Called after the daemon typed a command, so the page shows the Terminal tab.
    var onCommand: (() -> Void)? = nil
    /// The whole run's events for the suggestion rules (review M3); nil in a preview.
    var ruleEvents: ContextRuleEvents? = nil

    @State private var confirmClear = false
    @State private var exportNote: String?
    @State private var sizeDrafts: [RunSettingKey: String] = [:]
    /// The size choice picked but not saved yet: only "A number of tokens" waits for Save.
    @State private var sizeKindDraft: ContextSizeChoice.Kind?
    @State private var percentDrafts: [RunSettingKey: Int] = [:]

    var body: some View {
        let series = ContextSeries(
            events: events, marks: settings?.contextMarks ?? ContextMarks())
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                if !loaded {
                    plain(ContextTabText.loading)
                } else if !series.hasEvents {
                    plain(ContextTabText.empty)
                } else {
                    nowPart(series)
                    overTimePart(series)
                    partsPart(series)
                }
                suggestionsPart(series)
                settingsPart
            }
            .padding(.bottom, Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: settings?.runId) { await settings?.load() }
    }

    // MARK: Parts of the page

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        SectionCard(title) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func plain(_ text: String) -> some View {
        Text(text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func caption(_ text: String, color: Color = Color.av.textTertiary) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Now (rulings X2, X3)

    private func nowPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.now) {
            ContextNowMeter(series: series)
            if let source = ContextTabText.markSource(
                compactAt: series.compactAt, window: series.newestMain?.window)
            {
                caption(source, color: Color.av.textSecondary)
            } else {
                caption(ContextTabText.noFullMark, color: Color.av.textSecondary)
            }
            caption(ContextTabText.marks(series.marks))
            if let passed = ContextTabText.passed(series) {
                caption(passed, color: series.passedAct ? Color.av.errorWord : Color.av.degraded)
            }
            if let parts = series.parts {
                ContextOverheadLine(overhead: parts.overhead)
            } else {
                caption(ContextTabText.notMeasured)
            }
        }
    }

    // MARK: Over time (ruling X4)

    private func overTimePart(_ series: ContextSeries) -> some View {
        section(ContextTabText.overTime) {
            ContextSeriesChart(series: series)
                .frame(height: ContextSeriesChart.height)
            caption(ContextTabText.summary(series), color: Color.av.textSecondary)
            caption(ContextTabText.trend(series), color: Color.av.textSecondary)
            if !series.subagentPoints.isEmpty { caption(ContextTabText.subagentNote) }
            ContextChartLegend()
            Text(ContextTabText.overheadChart)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if series.overheadPoints.isEmpty {
                caption(ContextTabText.overheadChartEmpty)
            } else {
                ContextOverheadChart(series: series)
                    .frame(height: ContextOverheadChart.height)
            }
        }
    }

    // MARK: Parts (ruling X7, stage 1)

    private func partsPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.parts) {
            if let parts = series.parts {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    ForEach(parts.rows) { row in
                        partRow(row)
                        ForEach(row.servers) { server in serverRow(server) }
                    }
                }
                caption(ContextTabText.estimated)
            } else {
                caption(ContextTabText.notMeasuredLong, color: Color.av.textSecondary)
            }
            if let files { RunContextFiles(model: files) }
        }
    }

    private func partRow(_ row: ContextPartRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Circle()
                .fill(ContextSplitView.color(row.kind))
                .frame(width: Tokens.Spacing.s, height: Tokens.Spacing.s)
                .accessibilityHidden(true)
            Text(row.label)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .layoutPriority(1)
            Spacer(minLength: Tokens.Spacing.s)
            if let tokens = row.aboutTokens {
                Text(verbatim: "about " + SessionText.tokens(tokens))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize()
            }
            Text(verbatim: SessionText.bytes(row.bytes))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .frame(minWidth: 72, alignment: .trailing)
                .fixedSize()
            Text(verbatim: SessionText.percent(row.share))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .frame(minWidth: Tokens.Spacing.xl + Tokens.Spacing.s, alignment: .trailing)
                .fixedSize()
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func serverRow(_ server: ContextServerRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(verbatim: server.name)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: ContextTabText.server(server))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.leading, Tokens.Spacing.xl)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("MCP server \(server.name)")
        .accessibilityValue(ContextTabText.server(server))
    }

    // MARK: Suggestions (ruling X10) and the agent's commands (ruling X6)

    private func suggestionsPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.suggestions) {
            appliedRow(series)
            suggestionList(series)
            commandRow(series)
            exportRow
        }
    }

    @ViewBuilder private func suggestionList(_ series: ContextSeries) -> some View {
        if let settings, settings.isLoaded, let runState {
            let level = ContextAdviceInputs.level(rows: settings.rows)
            if ContextAdviceInputs.showsSuggestions(level) {
                if let ruleEvents, ruleEvents.loadFailed, ruleEvents.events.isEmpty {
                    caption(ContextSuggestionText.readFailed, color: Color.av.degraded)
                } else {
                    let found = suggestions(series, settings: settings, runState: runState)
                    let rows = advice?.rows(found) ?? found.map { ContextSuggestionText.row($0) }
                    let compact = compactState(series)
                    if rows.isEmpty {
                        caption(ContextSuggestionText.none, color: Color.av.textSecondary)
                    } else {
                        ForEach(rows) { row in
                            suggestionRow(row, settings: settings, compact: compact)
                        }
                    }
                    if !rows.isEmpty, let note = advice?.orderCaption {
                        caption(note, color: Color.av.textSecondary)
                    }
                    Color.clear.frame(height: 0)
                        .task(id: found.map(\.id.rawValue)) {
                            await advice?.rank(found)
                            await advice?.show(found)
                        }
                    if let note = advice?.reportNote { caption(note, color: Color.av.degraded) }
                    if let note = advice?.actionNote {
                        caption(note, color: Color.av.textSecondary)
                    }
                }
            } else {
                caption(ContextSuggestionText.off, color: Color.av.textSecondary)
            }
        } else {
            caption(ContextSuggestionText.noSettings, color: Color.av.textSecondary)
        }
    }

    /// The size Aviary applied at the run's start, with Undo (rulings B4 and B5). It shows at
    /// any level, also after the undo set `auto.context` to `suggest`.
    @ViewBuilder private func appliedRow(_ series: ContextSeries) -> some View {
        let source = ruleEvents?.advisorEvents ?? events
        if let applied = ContextAppliedSize.read(events: source, startSize: series.startSize) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: ContextSuggestionText.appliedLine(size: applied.size))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if advice?.isUndone(applied) ?? applied.undone {
                    caption(ContextSuggestionText.undoneLine, color: Color.av.textSecondary)
                } else {
                    if advice?.hasDaemon == true {
                        Button(ContextSuggestionText.undoTitle) {
                            Task { await advice?.undo(applied) }
                        }
                        .buttonStyle(.secondaryPill)
                    }
                    caption(ContextSuggestionText.undoHint, color: Color.av.textSecondary)
                }
                if let note = advice?.undoNote {
                    Text(verbatim: note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.degraded)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .rowCardFrame(interactive: false)
            .accessibilityElement(children: .contain)
        }
    }

    /// Review M3: the rules read the whole run when the page gives `ruleEvents`; a preview
    /// with no daemon reads the events it was given.
    private func suggestions(
        _ series: ContextSeries, settings: RunSettingsModel, runState: AviaryKit.RunState
    ) -> [ContextSuggestion] {
        if let ruleEvents {
            guard ruleEvents.hasLoaded else { return [] }
            return ruleEvents.suggestions(
                settings: ContextAdviceInputs.settings(
                    rows: settings.rows, compactAt: ruleEvents.compactAt, runState: runState))
        }
        return ContextAdvice.suggestions(
            events: events,
            settings: ContextAdviceInputs.settings(
                rows: settings.rows, compactAt: series.compactAt, runState: runState))
    }

    private func suggestionRow(
        _ row: ContextSuggestionRow, settings: RunSettingsModel, compact: ContextCommandButton
    ) -> some View {
        let applyState = ContextCommandButton.apply(row.suggestion.action, compact: compact)
        let chosen = advice?.choiceSent.contains(row.id) ?? false
        return VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Text(verbatim: row.measured)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: row.proposal)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Tokens.Spacing.s) {
                if row.applied {
                    caption(ContextSuggestionText.applied, color: Color.av.textSecondary)
                } else {
                    // Review H1: a `compactNow` Apply has the gate of "Compact now".
                    if let title = row.applyTitle, applyState != .hidden {
                        Button(title) {
                            Task {
                                await advice?.apply(row.suggestion) { action in
                                    await perform(action, settings: settings)
                                }
                            }
                        }
                        .buttonStyle(.primaryPill(busy: settings.savingKey == .contextSize))
                        .disabled(
                            advice == nil || settings.savingKey != nil || applyState != .enabled
                        )
                        .accessibilityLabel("\(ContextSuggestionText.apply): \(title)")
                    }
                    if !chosen {
                        Button(ContextSuggestionText.dismiss) {
                            Task { await advice?.dismiss(row.suggestion) }
                        }
                        .buttonStyle(.secondaryPill)
                        .disabled(advice == nil)
                        .accessibilityLabel("\(ContextSuggestionText.dismiss): \(row.proposal)")
                    }
                }
            }
            if !row.applied, row.applyTitle != nil, case .disabled(let reason) = applyState {
                caption(reason, color: Color.av.textSecondary)
            }
        }
        .rowCardFrame(interactive: false)
    }

    /// The action of an accepted suggestion; true when it succeeded (review L1).
    private func perform(_ action: ContextAdviceAction, settings: RunSettingsModel) async -> Bool {
        switch action {
        case .setContextSize(let size):
            await settings.save(.contextSize, value: String(size))
            if let error = settings.rowErrors[.contextSize] {
                advice?.actionNote = error
                return false
            }
            advice?.actionNote = ContextSuggestionText.sizeSaved(size)
            return true
        case .compactNow:
            guard let command = commands.compact, await type(.compact, shown: command) else {
                advice?.actionNote = sender?.lastTyped ?? ContextCommandText.notTyped
                return false
            }
            advice?.actionNote = nil
            return true
        }
    }

    /// Asks the daemon to type the command; it checks the gate again before it types
    /// (amendment C47).
    @discardableResult
    private func type(_ command: ContextCommand, shown: String) async -> Bool {
        guard let sender, await sender.send(command, shown: shown) else { return false }
        onCommand?()
        return true
    }

    private func compactState(_ series: ContextSeries) -> ContextCommandButton {
        ContextCommandButton.state(
            command: commands.compact, runState: runState ?? .completed,
            turnEnded: ContextTurn.ended(events: events),
            hasRequest: series.newestMain != nil, canType: sender != nil)
    }

    @ViewBuilder private func commandRow(_ series: ContextSeries) -> some View {
        let compact = compactState(series)
        let clear = ContextCommandButton.state(
            command: commands.clear, runState: runState ?? .completed,
            turnEnded: ContextTurn.ended(events: events),
            hasRequest: series.newestMain != nil, canType: sender != nil)
        let sending = sender?.sending ?? false
        if compact != .hidden || clear != .hidden {
            HStack(spacing: Tokens.Spacing.s) {
                if let command = commands.compact, compact != .hidden {
                    Button(ContextCommandText.compact) {
                        Task { await type(.compact, shown: command) }
                    }
                    .buttonStyle(.secondaryPill(busy: sending))
                    .disabled(compact != .enabled || sending)
                    .help(ContextCommandText.compactHelp(command))
                }
                if let command = commands.clear, clear != .hidden {
                    Button(ContextCommandText.clear) { confirmClear = true }
                        .buttonStyle(.secondaryPill)
                        .disabled(clear != .enabled || sending)
                        .confirmationDialog(
                            ContextCommandText.clearTitle, isPresented: $confirmClear
                        ) {
                            // The gate is asked again at the confirmation (review M1).
                            Button(ContextCommandText.clear, role: .destructive) {
                                Task { await type(.clear, shown: command) }
                            }
                        } message: {
                            Text(verbatim: ContextCommandText.clearMessage(command))
                        }
                }
            }
            if case .disabled(let reason) = compact {
                caption(reason, color: Color.av.textSecondary)
            } else if case .disabled(let reason) = clear {
                caption(reason, color: Color.av.textSecondary)
            }
            if let typed = sender?.lastTyped { caption(typed, color: Color.av.textSecondary) }
        }
    }

    @ViewBuilder private var exportRow: some View {
        if let advice {
            HStack(spacing: Tokens.Spacing.s) {
                Button(ContextSuggestionText.exportTitle) {
                    Task { await export(advice) }
                }
                .buttonStyle(.secondaryPill)
                .disabled(!advice.hasDaemon)
                if let exportNote { caption(exportNote, color: Color.av.textSecondary) }
            }
        }
    }

    /// Asks the daemon for the record, then the person for a place; writes only there.
    private func export(_ advice: ContextSuggestionsModel) async {
        let runId = advice.runId
        switch await advice.exportRecords() {
        case .empty: exportNote = ContextSuggestionText.exportEmpty
        case .failed(let reason): exportNote = reason
        case .text(let text):
            let panel = NSSavePanel()
            panel.nameFieldStringValue = ContextAdviceExport.fileName(runId: runId)
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try ContextAdviceExport.write(text, to: url)
                exportNote = ContextSuggestionText.exportSaved(url.lastPathComponent)
            } catch {
                exportNote = ContextSuggestionText.exportFailed
            }
        }
    }

    // MARK: Settings (section 3 of the plan)

    @ViewBuilder private var settingsPart: some View {
        section(ContextTabText.settings) {
            if let settings {
                if let error = settings.loadError, !settings.isLoaded {
                    caption(error, color: Color.av.errorWord)
                } else if !settings.isLoaded {
                    caption(RunSettingsText.loading, color: Color.av.textSecondary)
                } else {
                    let items = settings.contextItems()
                    ForEach(items) { item in settingRow(item, model: settings) }
                    caption(ContextTabText.settingsNote)
                }
            } else {
                caption(ContextTabText.settingsUnavailable, color: Color.av.textSecondary)
            }
        }
    }

    private func settingRow(_ item: ContextSettingItem, model: RunSettingsModel) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(item.title)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(width: RunSettingsTab.nameWidth, alignment: .leading)
                Text(verbatim: item.value)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                LevelTag(text: item.level)
                Spacer(minLength: Tokens.Spacing.s)
                control(item, model: model)
            }
            Group {
                if let limits = item.limits { caption(limits) }
                if let note = item.note { caption(note) }
                ForEach(item.help, id: \.self) { line in caption(line) }
                if let saved = item.savedNext { caption(saved, color: Color.av.textSecondary) }
                if let error = item.error { caption(error, color: Color.av.errorWord) }
            }
            .padding(.leading, RunSettingsTab.nameWidth + Tokens.Spacing.s)
        }
    }

    /// Agent default and Aviary decides save at once; a number waits for its Save.
    private func pickSizeKind(
        _ picked: ContextSizeChoice.Kind, saved: ContextSizeChoice, model: RunSettingsModel
    ) {
        switch picked {
        case .number:
            sizeKindDraft = saved.kind == .number ? nil : .number
        case .agentDefault, .aviaryDecides:
            sizeKindDraft = nil
            sizeDrafts[.contextSize] = nil
            let choice: ContextSizeChoice = picked == .agentDefault ? .agentDefault : .aviaryDecides
            guard choice != saved else { return }
            Task { await model.saveContextSizeChoice(choice) }
        }
    }

    private func numberText(_ saved: ContextSizeChoice) -> String {
        if case .tokens(let count) = saved { return String(count) }
        return ""
    }

    @ViewBuilder private func control(_ item: ContextSettingItem, model: RunSettingsModel)
        -> some View
    {
        let busy = model.savingKey != nil
        switch item.control {
        case .readOnly:
            EmptyView()
        case .size(let range, let current):
            if range != nil, let saved = model.contextSizeChoice {
                // Amendment C70: three choices; a number shows the field.
                let kind = sizeKindDraft ?? saved.kind
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Picker(
                        item.title,
                        selection: Binding(
                            get: { kind },
                            set: { picked in pickSizeKind(picked, saved: saved, model: model) })
                    ) {
                        ForEach(ContextSizeChoice.Kind.allCases) { option in
                            Text(ContextSizeChoices.title(option)).tag(option)
                                .selectionDisabled(
                                    option == .aviaryDecides
                                        && !model.canLetAviaryDecideContextSize)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(busy || !model.canSaveContextSize)
                    .accessibilityLabel(item.title)
                    if kind == .number {
                        let draft = sizeDrafts[item.key] ?? numberText(saved)
                        let value = ContextSettingRows.sizeValue(draft, range: range)
                            .flatMap(Int.init)
                        HStack(spacing: Tokens.Spacing.xs) {
                            TextField(
                                "Tokens",
                                text: Binding(
                                    get: { sizeDrafts[item.key] ?? numberText(saved) },
                                    set: { sizeDrafts[item.key] = $0 })
                            )
                            .font(Font.av(Tokens.textStyle("mono")))
                            .aviaryField()
                            .frame(width: 120)
                            .accessibilityLabel(ContextSizeChoices.title(.number))
                            Button(RunSettingsText.save) {
                                guard let value else { return }
                                Task {
                                    await model.saveContextSizeChoice(.tokens(value))
                                    if model.rowErrors[item.key] == nil {
                                        sizeDrafts[item.key] = nil
                                        sizeKindDraft = nil
                                    }
                                }
                            }
                            .buttonStyle(.secondaryPill(busy: model.savingKey == item.key))
                            .disabled(busy || value == nil || saved == .tokens(value ?? -1))
                        }
                    }
                    caption(ContextSizeChoices.help, color: Color.av.textSecondary)
                }
            }
        case .percent(let range, let current):
            let draft = percentDrafts[item.key] ?? current
            HStack(spacing: Tokens.Spacing.xs) {
                Stepper(
                    value: Binding(
                        get: { draft },
                        set: {
                            percentDrafts[item.key] = min(
                                max($0, range.lowerBound), range.upperBound)
                        }),
                    in: range
                ) {
                    Text(verbatim: "\(draft)%")
                        .font(Font.av(Tokens.textStyle("mono")))
                }
                .fixedSize()
                .accessibilityLabel(item.title)
                Button(RunSettingsText.save) {
                    Task {
                        await model.save(item.key, value: String(draft))
                        if model.rowErrors[item.key] == nil { percentDrafts[item.key] = nil }
                    }
                }
                .buttonStyle(.secondaryPill(busy: model.savingKey == item.key))
                .disabled(busy || draft == current)
            }
        case .choice(let options, let selection):
            Picker(
                item.title,
                selection: Binding(
                    get: { selection },
                    set: { id in
                        guard id != selection,
                            options.first(where: { $0.id == id })?.available == true
                        else { return }
                        Task { await model.save(item.key, value: id) }
                    })
            ) {
                ForEach(options) { option in
                    Text(verbatim: option.title).tag(option.id).disabled(!option.available)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(busy)
            .accessibilityLabel(item.title)
        }
    }
}

struct ContextNowMeter: View {
    let series: ContextSeries

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context in use")
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let fraction = series.fraction {
                    Text(verbatim: SessionText.percent(fraction))
                        .avStyle("bodyStrong")
                        .foregroundStyle(fill)
                }
            }
            if let segments {
                SegmentedMeterBar(segments: segments, limit: 1, marks: marks)
            } else {
                bar
            }
            Text(verbatim: detail)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let legend { MeterLegend(segments: legend) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context in use")
        .accessibilityValue(spoken)
    }

    private var detail: String {
        guard let tokens = series.tokens else { return SessionText.notReported }
        guard let mark = series.fullMark else { return SessionText.tokens(tokens) }
        return ContextTabText.detail(tokens: tokens, of: mark)
    }

    /// The warn and act marks, as parts of the bar, when the run knows its full mark.
    private var marks: [Double] {
        guard series.fullMark != nil else { return [] }
        return [Double(series.marks.warnAt) / 100, Double(series.marks.actAt) / 100]
    }

    /// The segments of the bar (Preen's segmented bar, design refresh plan section 3.4): each
    /// part of the newest request at its share of the context in use, so together they fill
    /// the bar as far as the plain bar did. Nil without parts or without a full mark.
    private var segments: [MeterSegment]? {
        guard let rows = series.parts?.rows, !rows.isEmpty, let fraction = series.fraction
        else { return nil }
        return rows.map { row in
            MeterSegment(
                id: row.label, name: row.label, value: row.share * fraction,
                tint: ContextSplitView.tint(row.kind), figure: figure(row))
        }
    }

    /// The legend: every part with its figure, then the free space when it is known.
    private var legend: [MeterSegment]? {
        guard let rows = series.parts?.rows, !rows.isEmpty else { return nil }
        var items = rows.map { row in
            MeterSegment(
                id: row.label, name: row.label, value: row.share,
                tint: ContextSplitView.tint(row.kind), figure: figure(row))
        }
        if let tokens = series.tokens, let mark = series.fullMark, mark > tokens {
            let free = ContextPart.Kind.free
            items.append(
                MeterSegment(
                    id: free.label, name: free.label, value: 0, tint: nil,
                    figure: SessionText.tokens(mark - tokens)))
        }
        return items
    }

    /// A part's figure: about its tokens when the request's tokens are known, else its share.
    private func figure(_ row: ContextPartRow) -> String {
        row.aboutTokens.map { "about " + SessionText.tokens($0) } ?? SessionText.percent(row.share)
    }

    private var spoken: String {
        var text = detail
        if let fraction = series.fraction { text += ", " + SessionText.percent(fraction) }
        switch series.level {
        case .act: text += ", past the act mark"
        case .warn: text += ", past the warn mark"
        case .normal: break
        }
        return text
    }

    private var fill: Color {
        switch series.level {
        case .normal: Color.av.accentChart
        case .warn: Color.av.degraded
        case .act: Color.av.errorWord
        }
    }

    private var bar: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                if let fraction = series.fraction, fraction > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(Tokens.Spacing.xs, width * fraction))
                }
                if series.fullMark != nil {
                    tick(at: width * Double(series.marks.warnAt) / 100)
                    tick(at: width * Double(series.marks.actAt) / 100)
                }
            }
        }
        .frame(height: Tokens.Spacing.s)
    }

    private func tick(at x: Double) -> some View {
        Rectangle()
            .fill(Color.av.textTertiary)
            .frame(width: 1)
            .offset(x: x)
    }
}

/// The fixed overhead (ruling X3): one number, with its meaning.
struct ContextOverheadLine: View {
    let overhead: ContextOverhead

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            // The number goes under its title when the two do not fit in one row, so a narrow
            // place (the session panel) never gets a row wider than itself.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    overheadTitle
                    Spacer(minLength: Tokens.Spacing.s)
                    overheadValue.lineLimit(1)
                }
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    overheadTitle
                    overheadValue.fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(ContextTabText.overheadMeaning + " " + ContextTabText.estimated)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var overheadTitle: some View {
        Text(ContextTabText.overheadTitle)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }

    private var overheadValue: some View {
        Text(verbatim: value)
            .avStyle("body")
            .foregroundStyle(Color.av.textPrimary)
            .monospacedDigit()
    }

    private var value: String {
        var text = SessionText.percent(overhead.share) + ", " + SessionText.bytes(overhead.bytes)
        if let tokens = overhead.aboutTokens { text += ", about " + SessionText.tokens(tokens) }
        return text
    }
}

/// The context tokens per request over the run (ruling X4): the main line, the full mark and
/// the two marks as lines, each compaction as a mark, and the subagent requests in a strip of
/// their own below.
struct ContextSeriesChart: View {
    let series: ContextSeries

    static let height: CGFloat = 180
    private static let stripHeight: CGFloat = 28

    var body: some View {
        Canvas { context, size in
            draw(in: &context, size: size)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context over time")
        .accessibilityValue(ContextTabText.chartLabel(series))
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let count = max(1, series.requests.count - 1)
        let mainHeight = max(1, size.height - Self.stripHeight - Tokens.Spacing.s)
        let top = Double(series.chartTop)
        func x(_ index: Int) -> Double { size.width * Double(index) / Double(count) }
        func y(_ tokens: Int64) -> Double { mainHeight * (1 - min(1, Double(tokens) / top)) }

        // Ground and the strip of the subagents.
        context.fill(
            Path(CGRect(x: 0, y: 0, width: size.width, height: mainHeight)),
            with: .color(Color.av.bgRaised.opacity(0.4)))
        let stripTop = mainHeight + Tokens.Spacing.s
        context.fill(
            Path(CGRect(x: 0, y: stripTop, width: size.width, height: Self.stripHeight)),
            with: .color(Color.av.bgRaised.opacity(0.4)))

        // The full mark and the two marks.
        func line(_ tokens: Int64?, _ color: Color, dashed: Bool) {
            guard let tokens else { return }
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y(tokens)))
            path.addLine(to: CGPoint(x: size.width, y: y(tokens)))
            context.stroke(
                path, with: .color(color),
                style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 3] : []))
        }
        line(series.fullMark, Color.av.textTertiary, dashed: false)
        line(series.markTokens(percent: series.marks.warnAt), Color.av.degraded, dashed: true)
        line(series.markTokens(percent: series.marks.actAt), Color.av.errorWord, dashed: true)

        // The compactions.
        for compaction in series.compactions {
            var path = Path()
            path.move(to: CGPoint(x: x(compaction.index), y: 0))
            path.addLine(to: CGPoint(x: x(compaction.index), y: mainHeight))
            context.stroke(path, with: .color(Color.av.textSecondary), lineWidth: 1)
        }

        // The main line.
        var main = Path()
        var started = false
        for request in series.mainPoints {
            guard let tokens = request.tokens else { continue }
            let point = CGPoint(x: x(request.index), y: y(tokens))
            if started { main.addLine(to: point) } else { main.move(to: point) }
            started = true
        }
        if series.mainPoints.count == 1, let only = series.mainPoints.first?.tokens {
            let p = CGPoint(x: x(series.mainPoints[0].index), y: y(only))
            main.addEllipse(in: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
        }
        context.stroke(main, with: .color(Color.av.accentChart), lineWidth: 1.5)

        // The subagents, apart: a bar per request, as tall as its share of the top.
        var subs = Path()
        for request in series.subagentPoints {
            guard let tokens = request.tokens else { continue }
            let h = max(1, Self.stripHeight * min(1, Double(tokens) / top))
            subs.addRect(
                CGRect(
                    x: x(request.index) - 1, y: stripTop + Self.stripHeight - h, width: 2, height: h
                ))
        }
        context.fill(subs, with: .color(Color.av.textSecondary))
    }
}

/// The key of the chart's lines.
struct ContextChartLegend: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.m) {
            entry("Main requests", Color.av.accentChart)
            entry("Full mark", Color.av.textTertiary)
            entry("Warn mark", Color.av.degraded)
            entry("Act mark", Color.av.errorWord)
            entry("Compaction or subagent", Color.av.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func entry(_ title: String, _ color: Color) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Rectangle().fill(color).frame(width: 10, height: 2).accessibilityHidden(true)
            Text(title)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .lineLimit(1)
        }
    }
}

/// The fixed overhead share of each main request (ruling X4): bars from 0 to 100%, on the same
/// x as the chart above.
struct ContextOverheadChart: View {
    let series: ContextSeries

    static let height: CGFloat = 48

    var body: some View {
        Canvas { context, size in
            let count = max(1, series.requests.count - 1)
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(Color.av.bgRaised.opacity(0.4)))
            var half = Path()
            half.move(to: CGPoint(x: 0, y: size.height / 2))
            half.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(
                half, with: .color(Color.av.textTertiary),
                style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            var bars = Path()
            for point in series.overheadPoints {
                let x = size.width * Double(point.index) / Double(count)
                let h = max(1, size.height * min(1, max(0, point.share)))
                bars.addRect(CGRect(x: x - 1.5, y: size.height - h, width: 3, height: h))
            }
            context.fill(bars, with: .color(Color.av.accentChart))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextTabText.overheadChart)
        .accessibilityValue(ContextTabText.overheadChartLabel(series))
    }
}
