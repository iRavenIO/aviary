import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// Premium plan C5: the "Viewed" mark per file and the file tree of the Review window.

private func row(_ path: String, flags: Set<ChangeFlag> = []) -> ChangeRow {
    ChangeRow(
        change: Change(
            changesetId: "cs1", path: path, kind: .modified, flags: flags,
            baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
            decision: .pending))
}

private func setSummary(total: Int) -> ChangeSetSummary {
    ChangeSetSummary(
        changeSet: ChangeSet(
            id: "cs1", runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, checkpointN: 1,
            state: .pending, createdAt: 1_796_205_600_000_000),
        total: total)
}

@MainActor
private func loadedModel(_ rows: [ChangeRow]) async -> (ReviewModel, FakeChangesClient) {
    let client = FakeChangesClient()
    client.set(summary: setSummary(total: rows.count), rows: rows)
    client.applyReply = ApplyResult(
        applyId: "ap1", status: .applied, rows: [], changeSet: setSummary(total: rows.count))
    let model = ReviewModel(runId: "r1", client: client, timeZone: TimeZone(identifier: "UTC")!)
    await model.load()
    return (model, client)
}

private func bytes(_ request: ApplyChangesRequest?) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(request)
}

@MainActor
@Suite struct ReviewViewedTests {
    @Test func viewedIsSetByHandAndNotByShowing() async {
        let (model, _) = await loadedModel([row("a.txt"), row("b.txt")])
        await model.show("a.txt")
        #expect(!model.isViewed("a.txt"))
        #expect(model.viewedCount == 0)
        model.setViewed("b.txt", true)
        #expect(model.isViewed("b.txt"))
        #expect(model.viewedCount == 1)
        #expect(model.viewedText == "1 of 2 viewed")
        model.setViewed("b.txt", false)
        #expect(model.viewedCount == 0)
    }

    @Test func aPathThatIsNotARowCannotBeMarked() async {
        let (model, _) = await loadedModel([row("a.txt")])
        model.setViewed("../../etc/passwd", true)
        model.setViewed("/etc/passwd", true)
        #expect(model.viewed.isEmpty)
        #expect(model.viewedCount == 0)
    }

    @Test func viewedDoesNotChangeTheSelection() async {
        let (model, _) = await loadedModel([row("a.txt"), row("p.json", flags: [.protected])])
        let before = model.selection
        model.setViewed("a.txt", true)
        model.setViewed("p.json", true)
        #expect(model.selection == before)
        // A protected file still needs its diff shown before it can be ticked.
        #expect(!model.canTick("p.json"))
        #expect(model.canApply)
        #expect(model.applyTitle == "Apply 1 file")
        #expect(model.approveTitle == "Approve and apply 1 file")
    }

    @Test func theApplyRequestIsTheSameWithAndWithoutViewedMarks() async throws {
        let rows = [row("a.txt"), row("b.txt"), row("src/c.swift")]
        let (plain, plainClient) = await loadedModel(rows)
        let (marked, markedClient) = await loadedModel(rows)
        // Leave b.txt out in both.
        plain.toggle("b.txt")
        marked.toggle("b.txt")
        for r in rows { marked.setViewed(r.change.path, true) }
        #expect(try bytes(plain.applyRequest()) == bytes(marked.applyRequest()))
        await plain.apply()
        await marked.apply()
        #expect(plainClient.applied.count == 1)
        #expect(markedClient.applied.count == 1)
        #expect(try bytes(plainClient.applied.first) == bytes(markedClient.applied.first))
        // The file left out is not in the request, though it was marked viewed.
        #expect(markedClient.applied.first?.selections == ["a.txt", "src/c.swift"])
        #expect(markedClient.applied.first?.selections.contains("b.txt") == false)
    }

    @Test func viewedAloneTicksNothing() async {
        let (model, client) = await loadedModel([row("a.txt")])
        model.toggle("a.txt")
        model.setViewed("a.txt", true)
        #expect(!model.canApply)
        await model.apply()
        #expect(client.applied.isEmpty)
    }
}

@Suite struct ReviewFileTreeTests {
    private func lines(_ paths: [String]) -> [String] {
        ReviewFileTree.entries(paths.map { row($0) }).map { entry in
            String(repeating: "  ", count: entry.depth)
                + (entry.kind == .folder ? entry.name + "/" : entry.name)
        }
    }

    @Test func foldersHoldTheirFilesFoldersFirst() {
        #expect(
            lines(["README.md", "src/app/main.swift", "src/app/view.swift", "src/lib.swift"]) == [
                "src/", "  app/", "    main.swift", "    view.swift", "  lib.swift", "README.md",
            ])
    }

    @Test func singleChildFoldersFoldIntoOneLine() {
        #expect(
            lines(["apps/Aviary/Core/Sources/A.swift", "apps/Aviary/Core/Sources/B.swift"]) == [
                "apps/Aviary/Core/Sources/", "  A.swift", "  B.swift",
            ])
    }

    @Test func fileEntriesKeepTheRawPathAndUniqueIds() {
        let entries = ReviewFileTree.entries([row("a/b.txt"), row("a/c.txt"), row("d.txt")])
        #expect(entries.compactMap(\.path) == ["a/b.txt", "a/c.txt", "d.txt"])
        #expect(Set(entries.map(\.id)).count == entries.count)
    }

    @MainActor @Test func theModelGivesTheSameTree() async {
        let rows = [row("x/y.txt"), row("z.txt")]
        let (model, _) = await loadedModel(rows)
        #expect(model.fileTree(model.rows) == ReviewFileTree.entries(rows))
    }

    @Test func anEmptyListGivesNoLines() {
        #expect(ReviewFileTree.entries([]).isEmpty)
    }

    // MARK: Negative: paths from the guest are text only

    @Test func unusualPathsStayAtTheTopAsPlainText() {
        let odd = [
            "../../etc/passwd", "/etc/passwd", "a/../b", "./x", "a//b", "trailing/", "",
            "bad\u{1}name/f.txt", "new\nline.txt", "del\u{7F}.txt",
        ]
        let entries = ReviewFileTree.entries((odd + ["ok/fine.txt"]).map { row($0) })
        let top = entries.filter { $0.kind == .file && $0.depth == 0 }
        // Every unusual path is one file line at the top, never a folder.
        #expect(top.count == odd.count)
        #expect(Set(top.compactMap(\.path)) == Set(odd))
        #expect(entries.filter { $0.kind == .folder }.map(\.name) == ["ok"])
        // Each shows its display path, so control characters are markers, not raw bytes.
        for entry in top {
            let shown = entry.name
            #expect(shown == ChangePathDisplay.display(entry.path!))
            #expect(!shown.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
        }
        #expect(!entries.contains { $0.kind == .folder && ($0.name == ".." || $0.name.isEmpty) })
    }

    @Test func aVeryDeepPathStaysAtTheTop() {
        let deep = Array(repeating: "d", count: 5000).joined(separator: "/") + "/f.txt"
        let entries = ReviewFileTree.entries([row(deep), row("d/g.txt")])
        #expect(entries.contains { $0.path == deep && $0.depth == 0 })
        #expect(entries.allSatisfy { $0.depth <= ReviewFileTree.maxDepth })
    }

    @Test func aFileAndAFolderOfTheSameNameBothShow() {
        #expect(lines(["a", "a/b.txt"]) == ["a/", "  b.txt", "a"])
    }

    @Test func duplicatePathsDoNotCrash() {
        let entries = ReviewFileTree.entries([row("a/b.txt"), row("a/b.txt")])
        #expect(entries.filter { $0.kind == .file }.count == 2)
    }
}
