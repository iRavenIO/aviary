import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Keys tab: the keys of the person, and the form that adds or replaces one.
struct KeysSection: View {
    @Bindable var model: KeysModel
    /// The ids of the projects to choose from.
    let projects: [String]

    static let explanation =
        "A run gets a placeholder in a variable, never the key. Aviary puts the key into the "
        + "request on its way to the hosts you name, and only there. Git over HTTPS uses it too."
    static let limits =
        "It works for a key that a request carries in a header or as the password of a sign-in. "
        + "It does not work for the password of a database, or for a service that signs each "
        + "request, such as AWS."

    var body: some View {
        SectionCard("Keys") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                caption(Self.explanation)
                if !model.isAvailable {
                    EmptyNote(AllSettingsText.unavailable)
                } else if model.hasLoaded, model.keys.isEmpty, model.draft == nil {
                    EmptyNote("No keys yet.")
                }
                ForEach(model.keys, id: \.slot) { key in
                    row(key)
                    if model.draft?.slot == key.slot { form }
                }
                if model.draft != nil, model.draft?.slot == nil { form }
                if let text = model.errorText { ResultLine(text: text, tone: .failure) }
                if let text = model.successText { ResultLine(text: text, tone: .success) }
                if model.isAvailable, model.draft == nil {
                    Button("Add a key") { model.add() }
                        .buttonStyle(.secondaryPill)
                        .disabled(model.isBusy)
                }
                caption(Self.limits)
            }
        }
        .task { await model.refresh() }
    }

    @ViewBuilder private func row(_ key: CredentialSummary) -> some View {
        if model.pendingRemoval == key.slot {
            HStack(spacing: Tokens.Spacing.s) {
                Text("Remove \(key.label)?").avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                Button("Remove") { Task { await model.confirmRemove() } }
                    .buttonStyle(.destructivePill(busy: model.isBusy))
                    .accessibilityLabel("Confirm: remove \(key.label)")
                Button("Cancel") { model.cancelRemove() }
                    .buttonStyle(.secondaryPill)
            }
        } else {
            HStack(alignment: .top, spacing: Tokens.Spacing.m) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: key.label).avStyle("bodyStrong")
                            .foregroundStyle(Color.av.textPrimary)
                        Text(verbatim: key.variable ?? "").avStyle("mono")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                    caption("Goes to \(key.hosts.joined(separator: ", "))")
                    caption(Self.scope(key.projects, known: projects))
                    if !key.hasSecret {
                        ResultLine(text: "The key is missing. Replace it.", tone: .failure)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Tokens.Spacing.s)
                Button("Replace") { model.replace(key) }
                    .buttonStyle(.secondaryPill)
                    .accessibilityLabel("Replace \(key.label)")
                Button("Remove") { model.askRemove(key.slot) }
                    .buttonStyle(.destructivePill)
                    .accessibilityLabel("Remove \(key.label)")
            }
            .disabled(model.isBusy)
        }
    }

    static func scope(_ ids: [String]?, known: [String]) -> String {
        guard let ids else { return "All projects" }
        let names = ProjectNames(known + ids)
        return ids.map(names.shown).joined(separator: ", ")
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            field("Name", "GitHub", \.name)
            field("Variable", "GITHUB_TOKEN", \.variable)
            field("Hosts", "github.com, api.github.com", \.hosts)
            field("Header, when the service has its own", "x-api-key", \.header)
            line("Projects") { projectChoice }
            line(model.draft?.slot == nil ? "Key" : "New key") {
                SecureField("Key", text: $model.secret)
                    .aviaryField()
                    .accessibilityLabel("The key")
            }
            HStack(spacing: Tokens.Spacing.s) {
                Button("Save") { Task { await model.save() } }
                    .buttonStyle(.primaryPill(busy: model.isBusy))
                Button("Cancel") { model.closeForm() }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.isBusy)
            }
        }
        .frame(maxWidth: PageLayout.columnMinWidth, alignment: .leading)
    }

    private func field(
        _ title: String, _ example: String, _ path: WritableKeyPath<KeysModel.Draft, String>
    ) -> some View {
        line(title) {
            TextField(
                example,
                text: Binding(
                    get: { model.draft?[keyPath: path] ?? "" },
                    set: { model.draft?[keyPath: path] = $0 })
            )
            .autocorrectionDisabled()
            .aviaryField()
            .accessibilityLabel(title)
        }
    }

    private func line(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            caption(title)
            content()
        }
    }

    private var projectChoice: some View {
        let chosen = model.draft?.projects
        let listed = Array(Set(projects).union(chosen ?? [])).sorted()
        let names = ProjectNames(listed)
        return Menu {
            Toggle(
                "All projects",
                isOn: Binding(
                    get: { chosen == nil }, set: { model.draft?.projects = $0 ? nil : [] }))
            Divider()
            ForEach(listed, id: \.self) { id in
                Toggle(
                    isOn: Binding(
                        get: { chosen?.contains(id) ?? false },
                        set: { on in
                            var next = chosen ?? []
                            if on { next.insert(id) } else { next.remove(id) }
                            model.draft?.projects = next
                        })
                ) { Text(verbatim: names.shown(id)) }
            }
        } label: {
            Text(verbatim: Self.choice(chosen, names)).aviaryMenuField()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Projects")
        .accessibilityValue(Self.choice(chosen, names))
    }

    static func choice(_ ids: Set<String>?, _ names: ProjectNames) -> String {
        guard let ids else { return "All projects" }
        if ids.isEmpty { return "Choose projects" }
        return ids.count == 1 ? names.shown(ids.first ?? "") : "\(ids.count) projects"
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
