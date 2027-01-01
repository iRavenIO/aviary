import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The lock above Settings, in the open sidebar and in the rail. It says whether an action that
/// needs the password goes on without it, and for how long. A click opens or closes it; when
/// Aviary asks each time, it leads to the setting.
struct SidebarLock: View {
    let lock: ActionLockModel
    var isRail = false
    let namespace: Namespace.ID
    let openSettings: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: lock.isOpen ? 1 : 3600)) { context in
            let left = lock.timeLeft(at: context.date)
            Group {
                if isRail {
                    SidebarRailItem(
                        title: Self.words(left: left, asksEachTime: lock.asksEachTime),
                        symbol: Self.symbol(isOpen: left != nil), selected: false,
                        namespace: namespace, action: act)
                } else {
                    SidebarRow(
                        title: left == nil ? "Locked" : "Unlocked",
                        symbol: Self.symbol(isOpen: left != nil), selected: false, note: left,
                        namespace: namespace, action: act
                    )
                    .help(Self.words(left: left, asksEachTime: lock.asksEachTime))
                    .accessibilityLabel(
                        Self.words(left: left, asksEachTime: lock.asksEachTime))
                }
            }
        }
        .task(id: lock.closesAt) {
            guard let end = lock.closesAt else { return }
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow) + 0.2))
            guard !Task.isCancelled else { return }
            await lock.refresh()
        }
    }

    static func symbol(isOpen: Bool) -> String { isOpen ? "lock.open" : "lock" }

    static func words(left: String?, asksEachTime: Bool) -> String {
        if let left { return "Unlocked, \(left) left. Click to lock." }
        return asksEachTime
            ? "Locked. Aviary asks for the password every time. Click for the setting."
            : "Locked. Click to unlock with your password."
    }

    private func act() {
        if lock.asksEachTime, !lock.isOpen { return openSettings() }
        Task { await lock.toggle() }
    }
}
