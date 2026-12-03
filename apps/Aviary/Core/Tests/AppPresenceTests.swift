import AppKit
import Foundation
import Testing

@testable import AviaryAppCore

private final class FakeLogin: LoginItemControl {
    var isEnabled = false
    var requiresApproval = false
    var failure: Error?
    func setEnabled(_ on: Bool) throws {
        if let failure { throw failure }
        isEnabled = on
    }
}

@Suite struct AppPresenceTests {
    @Test func policyTable() {
        #expect(AppPresence.activationPolicy(hideFromDock: true, visibleWindows: 0) == .accessory)
        #expect(AppPresence.activationPolicy(hideFromDock: true, visibleWindows: 1) == .regular)
        #expect(AppPresence.activationPolicy(hideFromDock: false, visibleWindows: 0) == .regular)
        #expect(AppPresence.activationPolicy(hideFromDock: false, visibleWindows: 2) == .regular)
    }

    @Test func hideFromDockDefaultsOn() {
        let defaults = UserDefaults(suiteName: "AppPresenceTests-\(UUID().uuidString)")!
        #expect(AppPresence.hideFromDock(in: defaults))
        defaults.set(false, forKey: AppPresence.hideFromDockKey)
        #expect(!AppPresence.hideFromDock(in: defaults))
    }

    @Test func fakeLoginControl() throws {
        let login = FakeLogin()
        let control: LoginItemControl = login
        #expect(!control.isEnabled)
        try control.setEnabled(true)
        #expect(login.isEnabled)
        login.failure = NSError(domain: "x", code: 1)
        #expect(throws: (any Error).self) { try control.setEnabled(false) }
        #expect(login.isEnabled)
    }

    @Test func keys() {
        #expect(AppPresence.openAtLoginKey == "openAtLogin")
        #expect(AppPresence.hideFromDockKey == "hideFromDockWhenClosed")
    }
}
