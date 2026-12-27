import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The per-run tool choice: the file store and how a choice
/// narrows the next start. Every test works in a temporary folder.
@Suite struct RunToolsTests {
    private static let run = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private static func folder() throws -> String {
        let path = NSTemporaryDirectory() + "aviary-run-tools-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func theStoreKeepsAChoicePerRun() throws {
        let store = FileRunToolStore(directory: try Self.folder() + "/run-tools")
        #expect(store.disabledMcp(run: Self.run) == [])
        try store.save(run: Self.run, disabledMcp: ["notion", "github"])
        #expect(store.disabledMcp(run: Self.run) == ["github", "notion"])
        try store.save(run: Self.run, disabledMcp: [])
        #expect(store.disabledMcp(run: Self.run) == [])
    }

    @Test func theStoreRefusesAnOddRunName() throws {
        let store = FileRunToolStore(directory: try Self.folder())
        #expect(throws: AviaryError.self) {
            try store.save(run: "../../etc/passwd", disabledMcp: ["a"])
        }
        #expect(store.disabledMcp(run: "../x") == [])
    }

    @Test func aBrokenFileReadsAsNoChoice() throws {
        let dir = try Self.folder()
        try Data("not json".utf8).write(to: URL(fileURLWithPath: dir + "/\(Self.run).json"))
        #expect(FileRunToolStore(directory: dir).disabledMcp(run: Self.run) == [])
    }

    @Test func noChoiceChangesNothing() {
        let result = RunToolChoice.apply(disabled: [], allow: nil, ways: ["mac": .copy])
        #expect(result.allow == nil)
        #expect(result.ways == ["mac": .copy])
    }

    @Test func aSwitchedOffMacServerGetsTheWayOffAndLeavesAllowAlone() {
        let result = RunToolChoice.apply(
            disabled: ["mac"], allow: nil, ways: ["mac": .connect, "other": .copy])
        #expect(result.ways == ["mac": .off, "other": .copy])
        #expect(result.allow == nil)
    }

    /// A switch only narrows: with no allow list, switching a project server off must not
    /// build one, or the agent would load the other servers without its own approval.
    @Test func aProjectSwitchWithNoAllowListGivesNoNewServer() {
        let result = RunToolChoice.apply(disabled: ["b"], allow: nil, ways: [:])
        #expect(result.allow == nil)
    }

    @Test func aSetAllowListLosesTheSwitchedOffName() {
        let result = RunToolChoice.apply(disabled: ["a"], allow: ["a", "z"], ways: [:])
        #expect(result.allow == ["z"])
        let none = RunToolChoice.apply(disabled: ["a"], allow: [], ways: [:])
        #expect(none.allow == [])
    }
}
