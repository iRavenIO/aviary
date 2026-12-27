import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private final class FakeLogin: LoginServiceControlling, @unchecked Sendable {
    var current: LoginServiceState = .notRegistered
    var opened = 0
    var state: LoginServiceState { current }
    func register() throws { current = .enabled }
    func unregister() throws { current = .notRegistered }
    func openLoginItems() { opened += 1 }
}

@Suite struct LoginServiceTests {
    @Test func everyStateHasADistinctSentence() {
        let all = LoginServiceState.allCases.map { LoginServiceText.sentence(for: $0) }
        #expect(Set(all).count == 4)
        #expect(all.allSatisfy { !$0.isEmpty && !$0.contains("\u{2014}") })
        #expect(LoginServiceText.sentence(for: .requiresApproval).contains("Login Items"))
    }

    @Test func registerAndUnregisterThroughAFake() throws {
        let f = FakeLogin()
        let s: LoginServiceControlling = f
        try s.register()
        #expect(s.state == .enabled)
        try s.unregister()
        #expect(s.state == .notRegistered)
        s.openLoginItems()
        #expect(f.opened == 1)
    }

    @Test func translocationCheck() {
        #expect(BundleLocation.check(bundlePath: "/Applications/Aviary.app") == .fine)
        #expect(BundleLocation.check(bundlePath: "/Users/a/Applications/Aviary.app") == .fine)
        #expect(
            BundleLocation.check(
                bundlePath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/Aviary.app")
                == .translocated)
        #expect(BundleLocation.check(bundlePath: "/Volumes/Aviary/Aviary.app") == .diskImage)
        #expect(BundleLocation.fine.sentence == nil)
        #expect(BundleLocation.translocated.sentence?.contains("Applications") == true)
        #expect(BundleLocation.diskImage.sentence?.contains("Applications") == true)
    }

    @Test func plistMatchesServiceNames() throws {
        // .../apps/Aviary/Core/Tests/LoginServiceTests.swift: four levels up is the repository.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("packaging/com.iraven.aviary.daemon.plist")
        let data = try Data(contentsOf: url)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == ServiceName.release)
        #expect(plist["BundleProgram"] as? String == "Contents/MacOS/aviaryd")
        #expect(plist["ProgramArguments"] as? [String] == ["aviaryd", "serve"])
        let mach = try #require(plist["MachServices"] as? [String: Bool])
        #expect(mach == [ServiceName.release: true])
        #expect(LiveLoginService.plistName == ServiceName.release + ".plist")
    }
}
