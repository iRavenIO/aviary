import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Session settings part of the right panel: the texts come from `SessionSettingsText`, the
/// changes go through `SessionSettingsModel`.
struct SessionSettingsView: View {
    @Bindable var model: SessionSettingsModel

    var body: some View {
        if let policy = model.policy {
            SessionSettingsPanel(
                rows: SessionSettingsText.lines(policy).map {
                    KeyValueRow(key: $0.key, value: $0.value)
                },
                networkNote: SessionSettingsText.networkFixed,
                rules: policy.rules.map {
                    SettingsRule(
                        id: $0.id, title: SessionSettingsText.ruleTitle($0),
                        detail: SessionSettingsText.ruleDetail($0), hasCredential: $0.hasCredential,
                        addedDuringRun: $0.addedDuringRun, removable: $0.removable)
                },
                canChange: model.canChange, isBusy: model.isBusy, errorText: model.errorText,
                hostInput: $model.hostInput,
                onAllow: { Task { await model.addHost() } },
                onRemove: { id in Task { await model.remove(ruleId: id) } })
        } else if let error = model.errorText {
            Text(verbatim: error)
                .avStyle("caption")
                .foregroundStyle(Color.av.errorWord)
        }
    }
}
