import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The "All settings" tab: every policy or preference key in its group, with its
/// value, where the value came from, its help, and a lock naming the policy for a forced key.
/// Read only: values change in the files.
struct AllSettingsSection: View {
    let model: AllSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            Text("Read only. Change a value in config.yaml or the project file.")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let error = model.loadError {
                ProblemStateView(
                    .failed, title: "The settings could not be read", message: error,
                    kept: "Nothing was changed.", actionTitle: "Try again",
                    busy: model.isLoading
                ) { Task { await model.refresh() } }
                .pageCard()
            } else if model.groups.isEmpty {
                if model.isLoading {
                    ContentShape(sentence: "Reading the settings.") { sampleCard }
                } else {
                    EmptyNote(AllSettingsText.empty).pageCard()
                }
            }
            ForEach(model.groups) { group in
                SectionCard(group.name) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(group.rows.enumerated()), id: \.element.path) { index, row in
                            if index > 0 { ListRowLine() }
                            rowView(row)
                        }
                    }
                }
            }
        }
        .task { await model.refresh() }
    }

    /// The shape of a group while the settings load; nobody sees its words.
    private var sampleCard: some View {
        SectionCard("Group") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<4, id: \.self) { index in
                    if index > 0 { ListRowLine() }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text("The name of a setting").avStyle("body")
                        Text("What the setting does for a run").avStyle("caption")
                    }
                    .foregroundStyle(Color.av.textSecondary)
                    .listRow()
                }
            }
        }
    }

    private func rowView(_ row: ConfigKeyRow) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: row.title)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: Tokens.Spacing.m)
                Text(verbatim: AllSettingsText.value(row))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.trailing)
                    .help(AllSettingsText.value(row))
                LevelTag(text: AllSettingsText.source(row.source))
            }
            Text(verbatim: row.path)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if row.locked || AllSettingsText.policy(row) != nil {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    if row.locked {
                        LineIcon("lock.fill")
                            .foregroundStyle(Color.av.textSecondary)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: Self.policyText(row))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !row.help.isEmpty {
                Text(verbatim: row.help)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .listRow()
        .accessibilityElement(children: .combine)
    }

    /// Who set the value; for a locked key also that it cannot be changed here.
    static func policyText(_ row: ConfigKeyRow) -> String {
        let who = AllSettingsText.policy(row) ?? "Set by a policy"
        return row.locked ? who + ". It cannot be changed here." : who
    }
}
