import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// "Keep running" in the run's right panel: one row with the switch, the restart
/// rule under it while it is on, or, for an ended run that waits for its restart, the daemon's note and the
/// way to end that.
struct KeepRunningGroup: View {
    let model: KeepRunningModel
    @AppStorage(AppPresence.openAtLoginKey) private var openAtLogin = false

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if model.isWaiting { waiting } else { control }
            if let error = model.errorText {
                ResultLine(text: error, tone: .failure)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var waiting: some View {
        PanelGroupTitle(KeepRunningText.title)
        text(model.waitingNote, "body", Color.av.textPrimary)
        Button(KeepRunningText.giveUp) { Task { await model.giveUp() } }
            .buttonStyle(.secondaryPill)
            .disabled(model.isBusy)
    }

    @ViewBuilder private var control: some View {
        if let by = model.keepLock {
            ClosedValue("\(KeepRunningText.title): \(model.isOn ? "On" : "Off")", note: by)
        } else {
            openControl
        }
    }

    @ViewBuilder private var openControl: some View {
        let reason = model.disabledReason
        Toggle(
            KeepRunningText.title,
            isOn: Binding(
                get: { model.isOn }, set: { on in Task { await model.set(on: on) } })
        )
        .toggleStyle(.aviaryRow)
        .disabled(reason != nil || model.isBusy)
        if let reason {
            text(reason, "caption", Color.av.textSecondary)
        } else if model.isOn {
            text(KeepRunningText.ruleTitle, "caption", Color.av.textSecondary)
            if let by = model.restartLock {
                ClosedValue(KeepRunningText.rule(model.rule), note: by)
            } else {
                ForEach(RestartRule.allCases, id: \.self) { rule in
                    Button(KeepRunningText.rule(rule)) {
                        Task { await model.set(on: true, rule: rule) }
                    }
                    .buttonStyle(.chip(selected: rule == model.rule))
                    .accessibilityAddTraits(rule == model.rule ? .isSelected : [])
                    .disabled(model.isBusy)
                }
            }
            if model.rule == .never {
                text(KeepRunningText.noticeNever, "caption", Color.av.textSecondary)
            } else {
                text(KeepRunningText.notice, "caption", Color.av.textSecondary)
                if let hint = KeepRunningText.hint(openAtLogin: openAtLogin, rule: model.rule) {
                    text(hint, "caption", Color.av.textSecondary)
                }
                text(KeepRunningText.limits, "caption", Color.av.textSecondary)
            }
        }
    }

    private func text(_ value: String, _ style: String, _ color: Color) -> some View {
        Text(verbatim: value)
            .avStyle(style)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The small mark of a run that keeps running, in the run list and the run's header.
struct KeepRunningMark: View {
    var body: some View {
        Image(systemName: KeepRunningText.symbol)
            .font(.av(symbol: Tokens.SymbolSize.regular))
            .foregroundStyle(Color.av.textSecondary)
            .accessibilityLabel(KeepRunningText.mark)
            .help(KeepRunningText.mark)
    }
}
