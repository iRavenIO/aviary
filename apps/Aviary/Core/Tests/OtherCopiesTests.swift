import Foundation
import Testing

@testable import AviaryAppCore

@Suite("OtherCopies")
struct OtherCopiesTests {
    let home = URL(fileURLWithPath: "/Users/u", isDirectory: true)
    let system = URL(fileURLWithPath: "/Applications/Aviary.app", isDirectory: true)
    var user: URL { home.appendingPathComponent("Applications/Aviary.app", isDirectory: true) }

    @Test func theCandidatesAreTheTwoApplicationsFolders() {
        #expect(OtherCopies.candidates(home: home).map(\.path) == [system.path, user.path])
    }

    @Test func anOlderCopyWithTheSameIdIsNamed() throws {
        let others = OtherCopies.find(
            thisBundle: system, bundleId: "com.iraven.aviary",
            candidates: OtherCopies.candidates(home: home),
            bundleIdentifier: { _ in "com.iraven.aviary" })
        #expect(others.map(\.path) == [user.path])
        let text = try #require(OtherCopies.sentence(thisBundle: system, others: others))
        #expect(text.contains(user.path))
        #expect(text.contains("open Aviary from /Applications"))
    }

    @Test func thisCopyIsNeverNamed() {
        let others = OtherCopies.find(
            thisBundle: URL(fileURLWithPath: "/Applications/./Aviary.app"),
            bundleId: "com.iraven.aviary", candidates: [system],
            bundleIdentifier: { _ in "com.iraven.aviary" })
        #expect(others.isEmpty)
        #expect(OtherCopies.sentence(thisBundle: system, others: others) == nil)
    }

    @Test func anAbsentCopyOrAnotherAppIsNotNamed() {
        let others = OtherCopies.find(
            thisBundle: system, bundleId: "com.iraven.aviary",
            candidates: OtherCopies.candidates(home: home),
            bundleIdentifier: { $0 == self.user ? "com.example.other" : nil })
        #expect(others.isEmpty)
    }

    @Test func anEmptyIdMatchesNothing() {
        let others = OtherCopies.find(
            thisBundle: system, bundleId: "", candidates: [user],
            bundleIdentifier: { _ in "" })
        #expect(others.isEmpty)
    }

    @Test func theIdIsReadFromTheInfoPlist() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let app = base.appendingPathComponent("Aviary.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.iraven.aviary"], format: .xml,
            options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        #expect(OtherCopies.identifier(of: app) == "com.iraven.aviary")
        #expect(OtherCopies.identifier(of: base.appendingPathComponent("None.app")) == nil)
    }
}
