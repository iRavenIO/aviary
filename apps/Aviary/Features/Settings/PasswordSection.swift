import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The "Password" card of the General tab: how long one password is good.
struct PasswordSection: View {
    let lock: ActionLockModel

    var body: some View {
        SectionCard("Password") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack(spacing: Tokens.Spacing.l) {
                    Text("Keep unlocked for")
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                    Spacer(minLength: Tokens.Spacing.m)
                    choice
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                Text(verbatim: Self.explanation)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = lock.error { ResultLine(text: error, tone: .failure) }
            }
        }
        .task { await lock.refresh() }
    }

    static let explanation =
        "Deleting a run and going on from an older log need an administrator's password. One "
        + "password is good for this time. Aviary also locks when the screen locks, the Mac "
        + "sleeps or Aviary quits. A longer time needs the password."

    @ViewBuilder private var choice: some View {
        if let state = lock.state {
            let title = ActionLockModel.title(minutes: state.minutes)
            if state.isManaged {
                ClosedValue(title, note: "Set by your policy")
            } else {
                Menu {
                    ForEach(lock.offered, id: \.self) { minutes in
                        Button {
                            Task { await lock.setMinutes(minutes) }
                        } label: {
                            if minutes == state.minutes {
                                Label(
                                    ActionLockModel.title(minutes: minutes),
                                    systemImage: "checkmark")
                            } else {
                                Text(verbatim: ActionLockModel.title(minutes: minutes))
                            }
                        }
                    }
                } label: {
                    Text(verbatim: title).aviaryMenuField()
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Keep unlocked for")
                .accessibilityValue(title)
                .disabled(lock.isWorking)
            }
        } else {
            Text("Not known")
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
        }
    }
}
