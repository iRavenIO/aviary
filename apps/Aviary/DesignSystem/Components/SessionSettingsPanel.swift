import SwiftUI

/// One allow rule as the Session settings part draws it. The text is plain.
public struct SettingsRule: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String?
    public let hasCredential: Bool
    public let addedDuringRun: Bool
    public let removable: Bool

    public init(
        id: String, title: String, detail: String? = nil, hasCredential: Bool = false,
        addedDuringRun: Bool = false, removable: Bool = false
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.hasCredential = hasCredential
        self.addedDuringRun = addedDuringRun
        self.removable = removable
    }
}

/// The "Session settings" part of the run's right panel: what the run may do, and while it is
/// live, a field to allow one more host and a Remove button on the rules that can be removed.
/// For an ended run `canChange` is false and no control is drawn.
public struct SessionSettingsPanel: View {
    let rows: [KeyValueRow]
    let networkNote: String?
    let rules: [SettingsRule]
    let canChange: Bool
    let isBusy: Bool
    let errorText: String?
    @Binding var hostInput: String
    let onAllow: () -> Void
    let onRemove: (String) -> Void

    public init(
        rows: [KeyValueRow], networkNote: String?, rules: [SettingsRule], canChange: Bool,
        isBusy: Bool = false, errorText: String? = nil, hostInput: Binding<String>,
        onAllow: @escaping () -> Void = {}, onRemove: @escaping (String) -> Void = { _ in }
    ) {
        self.rows = rows
        self.networkNote = networkNote
        self.rules = rules
        self.canChange = canChange
        self.isBusy = isBusy
        self.errorText = errorText
        self._hostInput = hostInput
        self.onAllow = onAllow
        self.onRemove = onRemove
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Session settings")
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                        Text(verbatim: row.key)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textSecondary)
                        Spacer(minLength: Tokens.Spacing.s)
                        Text(verbatim: row.value)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                    // The note belongs to the Network row, so it sits right under it.
                    if row.key == "Network", let networkNote {
                        Text(verbatim: networkNote)
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            rulesList
            if canChange { addField }
            if let errorText {
                Text(verbatim: errorText)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.errorWord)
                    .accessibilityLabel("Error: \(errorText)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var rulesList: some View {
        Text("Allowed")
            .font(Font.av(Tokens.textStyle("bodyStrong")))
            .foregroundStyle(Color.av.textPrimary)
            .padding(.top, Tokens.Spacing.xs)
        if rules.isEmpty {
            Text("No rules")
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textTertiary)
        }
        ForEach(rules) { rule in
            HStack(alignment: .top, spacing: Tokens.Spacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Tokens.Spacing.xs) {
                        Text(verbatim: rule.title)
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if rule.hasCredential {
                            Image(systemName: "lock.fill")
                                .font(.system(size: ComponentMetrics.chipSymbolSize))
                                .foregroundStyle(Color.av.textTertiary)
                                .help("This rule uses a credential")
                                .accessibilityLabel("Uses a credential")
                        }
                    }
                    if let detail = rule.detail {
                        Text(verbatim: detail)
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(2)
                    }
                    if rule.addedDuringRun {
                        Text("Added in this run")
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textTertiary)
                    }
                }
                Spacer(minLength: Tokens.Spacing.xs)
                if canChange && rule.removable {
                    Button("Remove") { onRemove(rule.id) }
                        .controlSize(.small)
                        .disabled(isBusy)
                        .accessibilityLabel("Remove the rule for \(rule.title)")
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var addField: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            TextField("Host, such as api.example.com", text: $hostInput)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit(onAllow)
                .accessibilityLabel("Host to allow")
            Button("Allow host", action: onAllow)
                .controlSize(.small)
                .disabled(isBusy || hostInput.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.top, Tokens.Spacing.xs)
    }
}

#Preview("SessionSettingsPanel · Dark") {
    PreviewPanel(scheme: .dark) { SessionSettingsGallery() }
}

#Preview("SessionSettingsPanel · Light") {
    PreviewPanel(scheme: .light) { SessionSettingsGallery() }
}

private struct SessionSettingsGallery: View {
    @State private var host = ""

    var body: some View {
        SessionSettingsPanel(
            rows: [KeyValueRow(key: "Profile", value: "standard")],
            networkNote: "Fixed for this run",
            rules: [SettingsRule(id: "a", title: "api.example.com:443", removable: true)],
            canChange: true, hostInput: $host
        )
        .frame(width: 260)
    }
}
