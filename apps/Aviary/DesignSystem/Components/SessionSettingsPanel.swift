import SwiftUI

/// One allow rule as the Session settings part draws it. The text is plain.
public struct SettingsRule: Identifiable, Equatable, Sendable {
    public var id: String { ids.first ?? title }
    /// The ids of the rules this row stands for; equal rules are shown once.
    public let ids: [String]
    public let title: String
    public let detail: String?
    public let hasCredential: Bool
    public let addedDuringRun: Bool
    public let removable: Bool

    public init(
        ids: [String], title: String, detail: String? = nil, hasCredential: Bool = false,
        addedDuringRun: Bool = false, removable: Bool = false
    ) {
        self.ids = ids
        self.title = title
        self.detail = detail
        self.hasCredential = hasCredential
        self.addedDuringRun = addedDuringRun
        self.removable = removable
    }
}

/// A picker row of the Session settings part: the options by id and title, and the id that is in
/// force. Choosing another option only asks; the selection changes when the caller says so.
public struct SettingsPicker {
    public let options: [(id: String, title: String)]
    public let selection: String
    public let onPick: (String) -> Void

    public init(
        options: [(id: String, title: String)], selection: String,
        onPick: @escaping (String) -> Void
    ) {
        self.options = options
        self.selection = selection
        self.onPick = onPick
    }
}

/// The "Session settings" part of the run's right panel: what the run may do, and while it is
/// live, a field to allow one more host and a Remove button on the rules that can be removed.
/// For an ended run `canChange` is false and no control is drawn.
public struct SessionSettingsPanel: View {
    let rows: [KeyValueRow]
    /// A short note under the row with this key.
    let notes: [String: String]
    /// A picker in place of the plain row with this key.
    let pickers: [String: SettingsPicker]
    let rules: [SettingsRule]
    let canChange: Bool
    let isBusy: Bool
    let errorText: String?
    @Binding var hostInput: String
    let onAllow: () -> Void
    let onRemove: ([String]) -> Void
    /// The one first row of open mode: every host is allowed.
    let openModeNote: String?
    /// The button "Allow all hosts" of allowlist mode; nil hides it.
    let onAllowAll: (() -> Void)?

    public init(
        rows: [KeyValueRow], notes: [String: String] = [:], pickers: [String: SettingsPicker] = [:],
        rules: [SettingsRule], canChange: Bool,
        isBusy: Bool = false, errorText: String? = nil, hostInput: Binding<String>,
        onAllow: @escaping () -> Void = {}, onRemove: @escaping ([String]) -> Void = { _ in },
        openModeNote: String? = nil, onAllowAll: (() -> Void)? = nil
    ) {
        self.rows = rows
        self.notes = notes
        self.pickers = pickers
        self.rules = rules
        self.canChange = canChange
        self.isBusy = isBusy
        self.errorText = errorText
        self._hostInput = hostInput
        self.onAllow = onAllow
        self.onRemove = onRemove
        self.openModeNote = openModeNote
        self.onAllowAll = onAllowAll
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
                        if let picker = pickers[row.key] {
                            pickerView(row.key, picker)
                        } else {
                            Text(verbatim: row.value)
                                .font(Font.av(Tokens.textStyle("body")))
                                .foregroundStyle(Color.av.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .accessibilityElement(children: pickers[row.key] == nil ? .combine : .contain)
                    // The note belongs to the Network row, so it sits right under it.
                    if let note = notes[row.key] {
                        Text(verbatim: note)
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

    private func pickerView(_ key: String, _ picker: SettingsPicker) -> some View {
        Picker(
            key,
            selection: Binding(
                get: { picker.selection },
                set: { if $0 != picker.selection { picker.onPick($0) } })
        ) {
            ForEach(picker.options, id: \.id) { Text($0.title).tag($0.id) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel(key)
    }

    @ViewBuilder private var rulesList: some View {
        HStack {
            Text("Allowed")
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: Tokens.Spacing.xs)
            if let onAllowAll {
                Button("Allow all hosts", action: onAllowAll)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .accessibilityHint("Switches this run to open network mode, after you confirm")
            }
        }
        .padding(.top, Tokens.Spacing.xs)
        if let openModeNote {
            Text(verbatim: openModeNote)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textPrimary)
        }
        if rules.isEmpty && openModeNote == nil {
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
                    Button("Remove") { onRemove(rule.ids) }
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
            notes: ["Profile": "Fixed for this run"],
            rules: [SettingsRule(ids: ["a"], title: "api.example.com:443", removable: true)],
            canChange: true, hostInput: $host
        )
        .frame(width: 260)
    }
}
