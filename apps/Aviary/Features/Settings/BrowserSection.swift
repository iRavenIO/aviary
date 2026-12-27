import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Browser tab of Settings: how long shared sign-ins stay, the
/// scopes that keep sign-ins with their sites, and "Remove" for a scope or a site.
struct BrowserSection: View {
    @Environment(\.closedKeys) private var closed
    let model: BrowserSignInsModel
    @State private var removing: String?
    @State private var startText = BrowserStartPage.standard

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            if let lock = closed.off(.browser) {
                SectionCard("Agent browser") { ClosedValue(lock.value, note: lock.by) }
            } else {
                SectionCard("Start page") { startRows }
                SectionCard("How long sign-ins stay") { keepRows }
            }
            SectionCard("Kept sign-ins") { listRows }
            Text(BrowserSignInsModel.honestText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await model.refresh() }
        .alert(
            "Remove sign-ins?",
            isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button("Cancel", role: .cancel) { removing = nil }
                .keyboardShortcut(.defaultAction)
            Button("Remove sign-ins", role: .destructive) {
                if let scope = removing { Task { await model.remove(scope: scope) } }
                removing = nil
            }
        } message: {
            Text(verbatim: removing.map(BrowserSignInsModel.confirmText(scope:)) ?? "")
        }
    }

    // MARK: Start page

    private var startRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.m) {
                TextField("https://iraven.io", text: $startText)
                    .aviaryField()
                    .onSubmit { Task { await model.setStartPage(startText) } }
                    .disabled(model.isWorking)
                    .accessibilityLabel("Start page")
                Button("Save") { Task { await model.setStartPage(startText) } }
                    .buttonStyle(.secondaryPill(busy: model.isWorking))
            }
            Text(
                "The first tab of a run's browser opens this page. Leave it empty for a blank tab."
            )
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            if let error = model.startPageError {
                ResultLine(
                    text: error, tone: .failure, kept: "The page saved before is kept.")
            }
        }
        .onChange(of: model.startPage, initial: true) { _, page in startText = page }
    }

    // MARK: Time

    private var keepRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            keepRow("One project", days: model.keep.projectDays, project: true)
            keepRow("All projects", days: model.keep.allDays, project: false)
            Text("A run's own sign-ins go when the run is deleted.")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let message = model.message {
                ResultLine(text: message, tone: model.messageTone.resultLineTone)
            }
        }
    }

    private func keepRow(_ title: String, days: Int?, project: Bool) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            Text(title)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: 0)
            SettingsMenu(
                "How long sign-ins stay for \(title.lowercased())",
                picker: SettingsPicker(
                    options: BrowserKeepTimes.choices.map {
                        (id: Self.id($0), title: BrowserSignInsModel.keepText($0))
                    },
                    selection: Self.id(days)
                ) { id in
                    // The menu speaks in words; the day count is looked up again.
                    guard let choice = BrowserKeepTimes.choices.first(where: { Self.id($0) == id })
                    else { return }
                    Task { await model.setKeep(days: choice, project: project) }
                },
                disabled: model.isWorking
            ) {
                Text(BrowserSignInsModel.keepText(days))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
            }
            .fixedSize()
        }
    }

    private static func id(_ days: Int?) -> String { days.map(String.init) ?? "always" }

    // MARK: List

    @ViewBuilder private var listRows: some View {
        if let error = model.loadError {
            ResultLine(
                text: error, tone: .failure, kept: "Kept sign-ins are not touched.",
                actionTitle: "Try again"
            ) { Task { await model.refresh() } }
        } else if model.groups.isEmpty {
            EmptyNote(
                "No sign-ins are kept. A site you sign in to in a run's browser appears here.")
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                ForEach(model.groups) { group in groupView(group) }
            }
        }
    }

    private func groupView(_ group: BrowserSignInsModel.Group) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tokens.Spacing.m) {
                Text(verbatim: group.title)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .help(group.folder ?? "")
                Spacer(minLength: Tokens.Spacing.s)
                if closed.off(.browser) == nil {
                    Button("Remove sign-ins") { removing = group.scope }
                        .buttonStyle(.destructivePill(busy: false))
                        .disabled(model.isWorking)
                        .accessibilityLabel("Remove all sign-ins of \(group.title)")
                }
            }
            ForEach(group.sites) { site in
                ListRowLine()
                HStack(spacing: Tokens.Spacing.m) {
                    Text(verbatim: site.site)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(site.site)
                    Text(verbatim: site.summary)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Tokens.Spacing.s)
                    if closed.off(.browser) == nil {
                        Button("Remove") {
                            Task { await model.remove(scope: site.scope, site: site.site) }
                        }
                        .buttonStyle(.secondaryPill)
                        .disabled(model.isWorking)
                        .accessibilityLabel("Remove the sign-ins of \(site.site)")
                    }
                }
                .listRow()
            }
        }
    }
}
