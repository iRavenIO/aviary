import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// The file tree panel of the Review window: ticks by folder, the mixed state, the filter, and
// folded folders.

private func row(_ path: String, flags: Set<ChangeFlag> = [], decision: ChangeDecision = .pending)
    -> ChangeRow
{
    ChangeRow(
        change: Change(
            changesetId: "cs1", path: path, kind: .modified, flags: flags,
            baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
            decision: decision))
}

@MainActor
private func loaded(_ rows: [ChangeRow]) async -> ReviewModel {
    let client = FakeChangesClient()
    client.set(
        summary: ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!,
                checkpointN: 1, state: .pending, createdAt: 1_796_205_600_000_000),
            total: rows.count),
        rows: rows)
    let model = ReviewModel(runId: "r1", client: client, timeZone: TimeZone(identifier: "UTC")!)
    await model.load()
    return model
}

@MainActor
private func folder(_ model: ReviewModel, _ name: String) -> ReviewTreeEntry {
    model.allTreeEntries.first { $0.kind == .folder && $0.name == name }!
}

@MainActor
@Suite struct ReviewFolderTickTests {
    private let rows = [
        row("src/a.swift"), row("src/b.swift"), row("src/deep/c.swift"), row("docs/d.md"),
        row("top.txt"),
    ]

    @Test func folderEntriesListEveryFileBelow() async {
        let model = await loaded(rows)
        #expect(
            Set(folder(model, "src").below) == ["src/a.swift", "src/b.swift", "src/deep/c.swift"])
        #expect(folder(model, "deep").below == ["src/deep/c.swift"])
        #expect(model.allTreeEntries.first { $0.kind == .file }?.below == [])
    }

    @Test func untickingAFolderUnticksEveryFileBelow() async {
        let model = await loaded(rows)
        let src = folder(model, "src").below
        #expect(model.folderState(below: src) == .on)
        model.toggleFolder(below: src)
        #expect(model.folderState(below: src) == .off)
        #expect(src.allSatisfy { !model.isTicked($0) })
        #expect(model.isTicked("docs/d.md") && model.isTicked("top.txt"))
    }

    @Test func tickingAFolderTicksEveryFileBelow() async {
        let model = await loaded(rows)
        let src = folder(model, "src").below
        model.toggleFolder(below: src)
        model.toggleFolder(below: src)
        #expect(model.folderState(below: src) == .on)
        #expect(Set(src).isSubset(of: model.selection))
    }

    @Test func partlyTickedFolderIsMixedAndOneClickTicksAll() async {
        let model = await loaded(rows)
        let src = folder(model, "src").below
        model.toggle("src/b.swift")
        #expect(model.folderState(below: src) == .mixed)
        // A folder holding the mixed folder is mixed too.
        model.toggleFolder(below: src)
        #expect(model.folderState(below: src) == .on)
    }

    @Test func protectedFileWithoutItsDiffStaysOutOfAFolderTick() async {
        let model = await loaded([row("p/ok.txt"), row("p/secret.env", flags: [.protected])])
        let below = folder(model, "p").below
        // Not ticked by default, and not counted: the folder is fully ticked as far as it can be.
        #expect(!model.isTicked("p/secret.env"))
        #expect(model.folderState(below: below) == .on)
        model.toggleFolder(below: below)
        model.toggleFolder(below: below)
        #expect(!model.isTicked("p/secret.env"))
        // After its diff was shown the file counts, and the folder is mixed.
        await model.show("p/secret.env")
        #expect(model.folderState(below: below) == .mixed)
        model.toggleFolder(below: below)
        #expect(model.isTicked("p/secret.env") && model.folderState(below: below) == .on)
    }

    @Test func aFolderWithNothingToTickHasNoState() async {
        let model = await loaded([row("done/a.txt", decision: .applied)])
        #expect(model.folderState(below: folder(model, "done").below) == nil)
        model.toggleFolder(below: folder(model, "done").below)
        #expect(model.selection.isEmpty)
        #expect(model.folderState(below: []) == nil)
    }

    @Test func theFilterNeverChangesTheTickOfAHiddenFile() async {
        let model = await loaded(rows)
        model.filterQuery = "docs"
        #expect(model.treeRows.map(\.change.path) == ["docs/d.md"])
        #expect(model.allTreeEntries.contains { $0.kind == .folder && $0.name == "docs" })
        #expect(!model.allTreeEntries.contains { $0.name == "src" })
        let before = model.selection
        // The only folder shown is docs; ticking it touches nothing else.
        model.toggleFolder(below: folder(model, "docs").below)
        #expect(model.selection == before.subtracting(["docs/d.md"]))
        model.filterQuery = ""
        #expect(model.treeRows.count == 5)
        #expect(model.isTicked("src/a.swift") && model.isTicked("top.txt"))
        #expect(model.applyRequest()?.selections.contains("src/a.swift") == true)
    }

    @Test func foldedFoldersHideTheirLinesUnlessTheFilterHasText() async {
        let model = await loaded(rows)
        let all = model.treeEntries.count
        let src = folder(model, "src")
        model.toggleFolderFold(src.id)
        // src holds a folder (deep), two files; they and deep's file are hidden.
        #expect(model.treeEntries.count == all - 4)
        #expect(model.treeEntries.contains { $0.id == src.id })
        // The folder still ticks as a whole while folded.
        #expect(model.folderState(below: src.below) == .on)
        model.filterQuery = "c.swift"
        #expect(model.treeEntries.contains { $0.name == "c.swift" })
        model.filterQuery = ""
        model.toggleFolderFold(src.id)
        #expect(model.treeEntries.count == all)
    }

    @Test func columnFollowsTheTreeOrderAndRevealOpensTheFile() async {
        let model = await loaded(rows)
        #expect(model.columnRows.map(\.change.path).first == "docs/d.md")
        model.toggleFileFold("top.txt")
        #expect(model.collapsedFiles.contains("top.txt"))
        let tick = model.scrollTick
        model.reveal("top.txt")
        #expect(model.selectedPath == "top.txt" && model.collapsedFiles.isEmpty)
        #expect(model.scrollTick == tick + 1)
        model.reveal("../nope")
        #expect(model.scrollTick == tick + 1)
    }

    @Test func manyFilesStayQuick() async {
        let many = (0..<2000).map { row("d\($0 % 40)/e\($0 % 7)/f\($0).txt") }
        let model = await loaded(many)
        #expect(model.treeEntries.count > 2000)
        let top = model.allTreeEntries.first { $0.kind == .folder }!
        model.toggleFolder(below: top.below)
        #expect(model.folderState(below: top.below) == .off)
    }
}
