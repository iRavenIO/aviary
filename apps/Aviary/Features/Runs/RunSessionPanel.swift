import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The session panel of a run: the tokens, the context meter, the numbers and the settings. It
/// reads the page's shared feed, so it stays live wherever it is drawn.
struct RunSessionPanel: View {
    let run: RunSummary
    let now: Date
    let feed: EventFeed?
    let settings: SessionSettingsModel?
    /// Loads the whole text of the events a background task's window shows; nil shows only what
    /// the events hold.
    var loader: (any EventBlobLoading)? = nil

    private var use: SessionUse { SessionUse(events: feed?.events ?? []) }

    var body: some View {
        let use = use
        return AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                tokensPart(use)
                contextPart(use)
                BackgroundTasksSection(
                    runId: feed?.runId ?? run.id, events: feed?.events ?? [],
                    runActive: Formatting.isActive(feed?.runState ?? run.state), loader: loader)
                group(
                    "Agent", rows: use.agentLines.map(Self.row),
                    note: use.hasAgentNumbers ? nil : SessionText.laterVersion)
                group("Host", rows: use.hostLines(duration: durationText).map(Self.row), note: nil)
                settingsPart
            }
            .padding(.horizontal, Tokens.Spacing.l)
            .padding(.bottom, Tokens.Spacing.l)
        }
        .accessibilityLabel("Session")
    }

    /// The Tokens group (ruling G1), above the context meter: the sums of every model call, then
    /// one line per model when the run used more than one.
    private func tokensPart(_ use: SessionUse) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Tokens")
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            KeyValueTable(rows: use.tokenLines.map(Self.row))
            let models = use.modelTokenLines
            if !models.isEmpty {
                KeyValueTable(rows: models.map(Self.row))
                    .accessibilityLabel("Tokens by model")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The context meter, and under it the split by kind when the newest event carried one
    /// (ruling H5); older runs show the meter alone.
    private func contextPart(_ use: SessionUse) -> some View {
        let split = use.contextSplit
        return VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ContextMeter(
                fraction: use.contextFraction, detail: meterDetail(use),
                percent: use.contextFraction.map(SessionText.percent))
            if !split.isEmpty {
                ContextSplitView(rows: split, free: use.contextFree)
            }
        }
    }

    private func meterDetail(_ use: SessionUse) -> String? {
        guard let used = use.contextTokens, let window = use.contextWindow else { return nil }
        return "\(SessionText.compact(used)) of \(SessionText.tokens(window))"
    }

    /// A group of key and value rows, drawn as `SessionPanel` draws its Agent and Host groups
    /// (copied from that component, where it is private), so the Background tasks group can sit
    /// between the meter and these groups (ruling G2).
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
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private static func row(_ line: SessionLine) -> KeyValueRow {
        KeyValueRow(key: line.key, value: line.value)
    }

    @ViewBuilder private var settingsPart: some View {
        if let settings {
            SessionSettingsView(model: settings)
        }
    }

    private var durationText: String? {
        guard let start = run.startedAt else { return nil }
        let end = run.endedAt.map(Formatting.date(from:)) ?? now
        return SessionText.duration(end.timeIntervalSince(Formatting.date(from: start)))
    }
}
