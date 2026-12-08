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
    /// Ids shown in the menu but not offered (greyed out).
    public let unavailable: Set<String>
    public let onPick: (String) -> Void

    public init(
        options: [(id: String, title: String)], selection: String,
        unavailable: Set<String> = [], onPick: @escaping (String) -> Void
    ) {
        self.options = options
        self.selection = selection
        self.unavailable = unavailable
        self.onPick = onPick
    }

    /// The title of the option in force; empty when the options do not hold it.
    public var selectedTitle: String {
        options.first { $0.id == selection }?.title ?? ""
    }
}

/// The sizes the menu picker and the closed groups read.
enum SettingsMenuMetrics {
    // Spec is silent: a small chevron pair, as the system's pop-up button shows.
    static let chevronSize = 9.0
    static let horizontalPadding = Tokens.Spacing.s
    static let verticalPadding = Tokens.Spacing.xs
    static let borderWidth = 1.0
    static let disclosureSize = 10.0
}

/// A picker in the refresh's look (ruling G11): a menu behind a bordered capsule that shows the
/// chosen option and a chevron, never a bare system picker on the ground colour. Choosing
/// another option only asks, as `SettingsPicker` says.
public struct SettingsMenu<Label: View>: View {
    let title: String
    let picker: SettingsPicker
    let disabled: Bool
    /// True makes the box as wide as its place, so a long word is not cut (owner's request,
    /// 6 December 2026).
    let fills: Bool
    let label: Label

    public init(
        _ title: String, picker: SettingsPicker, disabled: Bool = false, fills: Bool = false,
        @ViewBuilder label: () -> Label
    ) {
        self.title = title
        self.picker = picker
        self.disabled = disabled
        self.fills = fills
        self.label = label()
    }

    public var body: some View {
        Menu {
            Picker(
                title,
                selection: Binding(
                    get: { picker.selection },
                    set: { if $0 != picker.selection { picker.onPick($0) } })
            ) {
                ForEach(picker.options, id: \.id) { option in
                    Text(verbatim: option.title).tag(option.id)
                        .disabled(picker.unavailable.contains(option.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: Tokens.Spacing.xs) {
                label
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: SettingsMenuMetrics.chevronSize, weight: .semibold))
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Color.av.textPrimary)
            .frame(maxWidth: fills ? .infinity : nil)
            .padding(.horizontal, SettingsMenuMetrics.horizontalPadding)
            .padding(.vertical, SettingsMenuMetrics.verticalPadding)
            .background(Capsule().fill(Color.av.bgWindow))
            .overlay(
                Capsule().strokeBorder(
                    Color.av.named(FieldMetrics.borderToken),
                    lineWidth: SettingsMenuMetrics.borderWidth)
            )
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !fills, vertical: true)
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityValue(picker.selectedTitle)
    }
}

extension SettingsMenu where Label == Text {
    /// The menu with the chosen option's title as its label.
    public init(_ title: String, picker: SettingsPicker, disabled: Bool = false) {
        self.init(title, picker: picker, disabled: disabled) {
            Text(verbatim: picker.selectedTitle)
                .font(Font.av(Tokens.textStyle("body")))
        }
    }
}

/// A closed group of the session panel (ruling G11): a row with the title, a one-line summary
/// of its value and a disclosure chevron. A click opens the content in place.
public struct SettingsGroupRow<Content: View>: View {
    let title: String
    let summary: String
    /// True when the summary keeps its whole width before the title: a short summary, such as
    /// a count, that must not be cut.
    let summaryFirst: Bool
    @Binding var isOpen: Bool
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        _ title: String, summary: String, summaryFirst: Bool = false, isOpen: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.summary = summary
        self.summaryFirst = summaryFirst
        self._isOpen = isOpen
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion)) {
                    isOpen.toggle()
                }
            } label: {
                HStack(spacing: Tokens.Spacing.s) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: SettingsMenuMetrics.disclosureSize, weight: .semibold))
                        .foregroundStyle(Color.av.textTertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                    Text(title)
                        .avTextStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: Tokens.Spacing.s)
                    if !isOpen {
                        Text(verbatim: summary)
                            .avTextStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(summaryFirst ? 2 : 0)
                    }
                }
                .rowCardFrame()
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(summary)
            .accessibilityHint(isOpen ? "Closes the group" : "Opens the group")
            .accessibilityAddTraits(.isButton)
            if isOpen {
                content
                    .padding(.horizontal, RowCardMetrics.horizontalPadding)
                    .padding(.bottom, Tokens.Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// One closed group of the Session settings part: its title, the one-line summary shown while
/// it is closed, the keys of the rows it holds, and whether the allow rules sit in it.
public struct SettingsGroup: Identifiable {
    public var id: String { title }
    public let title: String
    public let summary: String
    public let keys: [String]
    public let holdsRules: Bool

    public init(title: String, summary: String, keys: [String], holdsRules: Bool = false) {
        self.title = title
        self.summary = summary
        self.keys = keys
        self.holdsRules = holdsRules
    }
}

/// A group drawn first in the Session settings list, before the groups of rows: its title, the
/// one-line summary shown while it is closed, and what it shows when open. The run's
/// Background tasks sit in it.
public struct SettingsLeadingGroup {
    public let title: String
    public let summary: String
    public let content: AnyView

    public init(title: String, summary: String, content: some View) {
        self.title = title
        self.summary = summary
        self.content = AnyView(content)
    }
}

/// The "Session settings" part of the run's right panel: what the run may do, and while it is
/// live, a field to allow one more host and a Remove button on the rules that can be removed.
/// For an ended run `canChange` is false and no control is drawn. With `groups` the rows sit in
/// closed groups (ruling G11); without, they are drawn one under the other.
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
    /// The button "Allow package registries"; nil hides it.
    let onAllowRegistries: (() -> Void)?
    let groups: [SettingsGroup]
    /// A group drawn before `groups`, closed unless its title is in `openGroups`.
    let leadingGroup: SettingsLeadingGroup?
    /// The titles of the groups that are open.
    @Binding var openGroups: Set<String>

    public init(
        rows: [KeyValueRow], notes: [String: String] = [:], pickers: [String: SettingsPicker] = [:],
        rules: [SettingsRule], canChange: Bool,
        isBusy: Bool = false, errorText: String? = nil, hostInput: Binding<String>,
        onAllow: @escaping () -> Void = {}, onRemove: @escaping ([String]) -> Void = { _ in },
        openModeNote: String? = nil, onAllowAll: (() -> Void)? = nil,
        onAllowRegistries: (() -> Void)? = nil,
        groups: [SettingsGroup] = [], leadingGroup: SettingsLeadingGroup? = nil,
        openGroups: Binding<Set<String>> = .constant([])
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
        self.onAllowRegistries = onAllowRegistries
        self.groups = groups
        self.leadingGroup = leadingGroup
        self._openGroups = openGroups
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Session settings")
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            if groups.isEmpty && leadingGroup == nil {
                rowList(rows)
                rulesList
                if canChange { addField }
            } else {
                groupList
            }
            if let errorText {
                Text(verbatim: errorText)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.errorWord)
                    .accessibilityLabel("Error: \(errorText)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var groupList: some View {
        let shape = RoundedRectangle(cornerRadius: CardMetrics.radius, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            if let leadingGroup {
                SettingsGroupRow(
                    leadingGroup.title, summary: leadingGroup.summary,
                    isOpen: open(leadingGroup.title)
                ) { leadingGroup.content }
            }
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 || leadingGroup != nil { Divider().overlay(Color.av.separator) }
                SettingsGroupRow(group.title, summary: group.summary, isOpen: open(group.title)) {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        rowList(rows.filter { group.keys.contains($0.key) })
                        if group.holdsRules {
                            rulesList
                            if canChange { addField }
                        }
                    }
                }
            }
        }
        .padding(Tokens.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.av.bgCard, in: shape)
        .overlay(shape.strokeBorder(Color.av.edgeGradient, lineWidth: CardMetrics.edgeWidth))
    }

    private func open(_ title: String) -> Binding<Bool> {
        Binding(
            get: { openGroups.contains(title) },
            set: { isOpen in
                if isOpen { openGroups.insert(title) } else { openGroups.remove(title) }
            })
    }

    private func rowList(_ rows: [KeyValueRow]) -> some View {
        VStack(spacing: Tokens.Spacing.xs) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if let picker = pickers[row.key] {
                    // The key and the picker side by side; when they do not fit in the column,
                    // the picker sits under its key, so neither is cut.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                            rowKey(row.key)
                            Spacer(minLength: Tokens.Spacing.s)
                            menu(row.key, picker)
                        }
                        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                            rowKey(row.key)
                            menu(row.key, picker, maxWidth: Tokens.Panel.effortMaxWidth)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .contain)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                        Text(verbatim: row.key)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: Tokens.Spacing.s)
                        Text(verbatim: row.value)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
                // The note belongs to the Network row, so it sits right under it.
                if let note = notes[row.key] {
                    Text(verbatim: note)
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func rowKey(_ key: String) -> some View {
        Text(verbatim: key)
            .font(Font.av(Tokens.textStyle("body")))
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
    }

    /// The label never grows past the panel's token, so a long option cannot make the session
    /// panel wider than its column.
    private func menu(
        _ key: String, _ picker: SettingsPicker,
        maxWidth: Double = Tokens.Panel.valueMaxWidth
    ) -> some View {
        SettingsMenu(key, picker: picker, disabled: isBusy) {
            Text(verbatim: picker.selectedTitle)
                .font(Font.av(Tokens.textStyle("body")))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: maxWidth, alignment: .trailing)
        }
        .help(picker.selectedTitle)
    }

    @ViewBuilder private var rulesList: some View {
        HStack {
            Text("Allowed")
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: Tokens.Spacing.xs)
            if let onAllowAll {
                Button("Allow all hosts", action: onAllowAll)
                    .buttonStyle(.secondaryPill)
                    .disabled(isBusy)
                    .accessibilityHint("Switches this run to open network mode, after you confirm")
            }
        }
        .padding(.top, Tokens.Spacing.xs)
        if let onAllowRegistries {
            Button("Allow package registries", action: onAllowRegistries)
                .buttonStyle(.secondaryPill)
                .disabled(isBusy || !canChange)
                .help(
                    "The package hosts of common languages, Ubuntu, GitHub, GitLab and Bitbucket, so the agent can install packages"
                )
                .accessibilityHint(
                    "Adds the package hosts of common languages, Ubuntu, GitHub, GitLab and Bitbucket to this run"
                )
        }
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
                        .buttonStyle(.chip)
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
                .aviaryField()
                .onSubmit(onAllow)
                .accessibilityLabel("Host to allow")
            Button("Allow host", action: onAllow)
                .buttonStyle(.secondaryPill)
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
    @State private var open: Set<String> = ["Network"]

    var body: some View {
        SessionSettingsPanel(
            rows: [
                KeyValueRow(key: "Profile", value: "standard"),
                KeyValueRow(key: "Network", value: "Allowlist"),
            ],
            notes: ["Network": "Fixed for this run"],
            rules: [SettingsRule(ids: ["a"], title: "api.example.com:443", removable: true)],
            canChange: true, hostInput: $host,
            groups: [
                SettingsGroup(title: "Run", summary: "standard", keys: ["Profile"]),
                SettingsGroup(
                    title: "Network", summary: "Allowlist, 1 rule", keys: ["Network"],
                    holdsRules: true),
            ],
            openGroups: $open
        )
        .frame(width: 260)
    }
}
