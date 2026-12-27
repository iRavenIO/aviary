import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The entries of a Ports or Firewall list with Remove per entry and the add control of its
/// kind. Every change goes through the model, which saves
/// the whole list with `setProjectSetting`.
struct RunSettingListEditor: View {
    let model: RunSettingsModel
    let key: RunSettingKey
    let title: String
    let kind: RunSettingListKind
    let entries: [RunSettingEntry]
    let countries: [RunSettingCountry]
    /// The text of an empty list; nil takes the one of the kind.
    var emptyText: String?

    @State private var text = ""
    @State private var macPort = ""
    @State private var guestPort = ""
    @State private var choosing = false
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Self.entryList(entries, emptyText: emptyLine) { value in
                Task { await model.removeEntry(key, value) }
            } busy: {
                model.savingKey != nil
            }
            addControl
        }
    }

    private var busy: Bool { model.savingKey != nil }

    private var emptyLine: String {
        if let emptyText { return emptyText }
        return defaultEmptyText
    }

    private var defaultEmptyText: String {
        switch kind {
        case .countries: RunSettingsText.noCountries
        // Not set and an empty list read differently.
        case .mcpServers: model.mcpAllowState.text
        default: RunSettingsText.emptyList
        }
    }

    private var full: Bool { model.editableList(key).count >= RunSettingsModel.limit(of: key) }

    @ViewBuilder private var addControl: some View {
        switch kind {
        case .mcpServers:
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                typedField
                HStack(spacing: Tokens.Spacing.s) {
                    Button(RunSettingsText.mcpAllowAll) {
                        Task { await model.allowAllMcpServers() }
                    }
                    .buttonStyle(.secondaryPill)
                    .disabled(busy || model.row(key)?.projectValues == nil)
                    Button(RunSettingsText.mcpAllowNone) {
                        Task { await model.allowNoMcpServer() }
                    }
                    .buttonStyle(.secondaryPill)
                    .disabled(busy || model.mcpAllowState == .noServer)
                }
                Text(RunSettingsText.mcpNote)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .hosts, .addresses:
            typedField
        case .ports:
            HStack(spacing: Tokens.Spacing.s) {
                TextField(
                    RunSettingsText.macPort, text: $macPort,
                    prompt: Text(RunSettingsText.sameAsGuest)
                )
                .labelsHidden()
                .font(Font.av(Tokens.textStyle("mono")))
                .aviaryField()
                .accessibilityLabel(RunSettingsText.macPort)
                Text(verbatim: "\u{2192}")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityHidden(true)
                TextField(
                    RunSettingsText.guestPort, text: $guestPort,
                    prompt: Text(RunSettingsText.guestPort)
                )
                .labelsHidden()
                .font(Font.av(Tokens.textStyle("mono")))
                .aviaryField()
                .onSubmit(addPort)
                .accessibilityLabel(RunSettingsText.guestPort)
                Button(RunSettingsText.add, action: addPort)
                    .buttonStyle(.secondaryPill)
                    .disabled(
                        busy || full || guestPort.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                    .accessibilityLabel("Add port")
            }
        case .countries:
            if countries.isEmpty {
                Text(RunSettingsText.noCountryTable)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                Button(RunSettingsText.addCountry) { choosing = true }
                    .buttonStyle(.secondaryPill)
                    .disabled(busy || full)
                    .accessibilityLabel("Add a blocked country")
                    .popover(isPresented: $choosing, arrowEdge: .bottom) { countryPicker }
            }
        }
    }

    /// A typed entry with Add: a host, an address or an MCP server name.
    private var typedField: some View {
        HStack(spacing: Tokens.Spacing.s) {
            TextField(title, text: $text, prompt: Text(prompt))
                .labelsHidden()
                .font(Font.av(Tokens.textStyle("mono")))
                .aviaryField()
                .onSubmit(add)
                .accessibilityLabel("New entry for \(title)")
            Button(RunSettingsText.add, action: add)
                .buttonStyle(.secondaryPill)
                .disabled(busy || full || text.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Add to \(title)")
        }
    }

    private var prompt: String {
        switch kind {
        case .addresses: RunSettingsText.addressPrompt
        case .mcpServers: RunSettingsText.mcpPrompt
        default: RunSettingsText.hostPrompt
        }
    }

    /// A searchable list of the table's countries; those already in the list are left out.
    private var countryPicker: some View {
        let taken = Set(model.editableList(key))
        let shown = RunSettingCountries.filter(countries, query: query).filter {
            !taken.contains($0.code)
        }
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            TextField(
                RunSettingsText.searchCountries, text: $query,
                prompt: Text(RunSettingsText.searchCountries)
            )
            .aviaryField()
            .labelsHidden()
            .accessibilityLabel(RunSettingsText.searchCountries)
            if shown.isEmpty {
                Text(RunSettingsText.noCountryMatch)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            AvScroll {
                LazyVStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    ForEach(shown) { country in
                        Button {
                            choosing = false
                            query = ""
                            Task { await model.addCountry(country.code) }
                        } label: {
                            Text(verbatim: country.title)
                                .avStyle("body")
                                .foregroundStyle(Color.av.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Block \(country.name)")
                    }
                }
            }
        }
        .padding(Tokens.Spacing.m)
        // Spec is silent on the popover's size; the sidebar's width tokens keep it in the
        // design system's scale.
        .frame(width: Tokens.Sidebar.maximumWidth, height: Tokens.Sidebar.maximumWidth)
    }

    private func add() {
        let entry = text
        guard !entry.trimmingCharacters(in: .whitespaces).isEmpty, !busy else { return }
        Task {
            await model.addEntry(key, entry)
            if model.rowErrors[key] == nil { text = "" }
        }
    }

    private func addPort() {
        let mac = macPort
        let guest = guestPort
        guard !busy else { return }
        Task {
            await model.addPort(macPort: mac, guestPort: guest)
            if model.rowErrors[key] == nil {
                macPort = ""
                guestPort = ""
            }
        }
    }

    /// The ports of a run whose project list cannot be saved: their states, without controls.
    static func readOnlyPorts(_ entries: [RunSettingEntry]) -> some View {
        entryList(entries, emptyText: RunSettingsText.emptyList, remove: { _ in }, busy: { true })
    }

    /// One line per entry: its title, its note (the live state of a port) and Remove.
    static func entryList(
        _ entries: [RunSettingEntry], emptyText: String, remove: @escaping (String) -> Void,
        busy: @escaping () -> Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if entries.isEmpty {
                Text(emptyText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            ForEach(entries) { entry in
                HStack(spacing: Tokens.Spacing.s) {
                    Text(verbatim: entry.title)
                        .font(Font.av(Tokens.textStyle("mono")))
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(entry.title)
                    if let note = entry.note { entryNote(note, isProblem: entry.isProblem) }
                    Spacer(minLength: Tokens.Spacing.s)
                    if entry.removable {
                        Button(RunSettingsText.remove) { remove(entry.value) }
                            .buttonStyle(.secondaryPill)
                            .fixedSize()
                            .disabled(busy())
                            .accessibilityLabel("Remove \(entry.title)")
                    }
                }
                .frame(minHeight: Tokens.Control.height)
            }
        }
    }

    /// The live state of a port. A problem is an icon in its colour and a word in the text's.
    private static func entryNote(_ note: String, isProblem: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            if isProblem {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(Color.av.errorWord)
                    .accessibilityHidden(true)
            }
            Text(verbatim: note)
                .avStyle("caption")
                .foregroundStyle(isProblem ? Color.av.textPrimary : Color.av.textSecondary)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }
}
