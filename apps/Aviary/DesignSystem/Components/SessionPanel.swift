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

#Preview("SessionPanel · Dark") {
    PreviewPanel(scheme: .dark) { SessionPanelGallery() }
}

#Preview("SessionPanel · Light") {
    PreviewPanel(scheme: .light) { SessionPanelGallery() }
}

private struct SessionPanelGallery: View {
    var body: some View {
        SessionPanel(
            meter: ContextMeter(fraction: nil, detail: nil, percent: nil),
            agentRows: [KeyValueRow(key: "Model", value: "Not reported")],
            hostRows: [KeyValueRow(key: "Requests", value: "12")],
            agentNote: "The agent's own numbers arrive with a later version."
        )
        .frame(width: 260)
    }
}
