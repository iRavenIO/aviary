import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the lock of the sidebar and the card of its setting, closed, open and set by a policy.
@MainActor @Suite struct LockRenderTests {
    private struct Client: ActionLockClient {
        let state: ActionLockState
        func actionLock(_ request: ActionLockRequest) async throws -> ActionLockState { state }
    }

    private func lock(_ state: ActionLockState) async -> ActionLockModel {
        let model = ActionLockModel(
            client: Client(state: state), authorizer: FixtureDeleteAuthorizer())
        await model.refresh()
        return model
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarAndRail(scheme: ColorScheme) async throws {
        for (name, seconds) in [("locked", 0), ("unlocked", 250)] {
            let lock = await lock(ActionLockState(secondsLeft: seconds, minutes: 5))
            let view = HStack(spacing: 20) {
                SidebarView(selection: .constant(.runs), version: "0.1.5", lock: lock)
                    .frame(width: SidebarLayout.fullWidth)
                SidebarRail(selection: .constant(.runs), lock: lock)
            }
            try ShellRenderTests.render(
                view, name: "lock-\(name)", scheme: scheme, width: 340, height: 520)
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func card(scheme: ColorScheme) async throws {
        let states = [
            ActionLockState(secondsLeft: 0, minutes: 5),
            ActionLockState(secondsLeft: 0, minutes: 0),
            ActionLockState(secondsLeft: 0, minutes: 1, isManaged: true),
        ]
        var locks: [ActionLockModel] = []
        for state in states { locks.append(await lock(state)) }
        let view = VStack(spacing: 16) {
            ForEach(Array(locks.enumerated()), id: \.offset) { PasswordSection(lock: $0.element) }
        }
        .padding(16)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "lock-card", scheme: scheme, width: 620, height: 520)
    }

    @Test func theWordsSayWhatAClickDoes() {
        #expect(
            SidebarLock.words(left: "4:09", asksEachTime: false)
                == "Unlocked, 4:09 left. Click to lock.")
        #expect(SidebarLock.words(left: nil, asksEachTime: true).contains("every time"))
        #expect(SidebarLock.words(left: nil, asksEachTime: false).contains("unlock"))
    }
}
