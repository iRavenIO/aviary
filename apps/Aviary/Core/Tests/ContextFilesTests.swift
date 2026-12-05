import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private let runId = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

private let sampleEntry = ContextEntryListing(
    id: "memory", title: "Memory", base: .home, folder: true, status: .ok,
    files: [
        ContextFileItem(name: "CLAUDE.md", size: 1_200), ContextFileItem(name: "a.md", size: 5),
    ])

/// A daemon with fixed answers; a gate can hold the first read back.
private final class FakeFilesClient: ContextFilesClient, @unchecked Sendable {
    private let lock = NSLock()
    var listing: Result<ContextFilesReply, Error>
    var file: Result<ContextFileReply, Error>
    private var _listCalls = 0
    private var _reads: [ContextFileRequest] = []
    /// Held-back first read: resumed by `release`.
    private var held: CheckedContinuation<Void, Never>?
    var holdFirstRead = false

    init(
        listing: Result<ContextFilesReply, Error> = .success(
            ContextFilesReply(entries: [sampleEntry])),
        file: Result<ContextFileReply, Error> = .success(
            ContextFileReply(text: "hello", size: 5, truncated: false))
    ) {
        self.listing = listing
        self.file = file
    }

    var listCalls: Int { lock.withLock { _listCalls } }
    var reads: [ContextFileRequest] { lock.withLock { _reads } }

    func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        lock.withLock { _listCalls += 1 }
        return try listing.get()
    }

    func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        let first = lock.withLock { () -> Bool in
            _reads.append(request)
            return holdFirstRead && _reads.count == 1
        }
        if first { await withCheckedContinuation { c in lock.withLock { held = c } } }
        return try file.get()
    }

    func release() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { held = nil }
            return held
        }
        c?.resume()
    }

    var isHolding: Bool { lock.withLock { held != nil } }
}

@MainActor
@Suite struct ContextFilesTests {
    @Test func nothingLoadsByItself() {
        let client = FakeFilesClient()
        let model = ContextFilesModel(runId: runId, client: client)
        #expect(model.state == .idle)
        #expect(client.listCalls == 0)
        #expect(!model.sheetShown)
    }

    @Test func loadFillsTheList() async {
        let client = FakeFilesClient()
        let model = ContextFilesModel(runId: runId, client: client)
        await model.load()
        #expect(model.state == .loaded([sampleEntry]))
        #expect(client.listCalls == 1)
    }

    @Test func loadFailureShowsTheDaemonsText() async {
        let client = FakeFilesClient(
            listing: .failure(AviaryError(.configInvalid, message: "The run is not running.")))
        let model = ContextFilesModel(runId: runId, client: client)
        await model.load()
        #expect(model.state == .failed("The run is not running."))
    }

    @Test func openHoldsTheFile() async {
        let client = FakeFilesClient(
            file: .success(ContextFileReply(text: "abc", size: 900, truncated: true)))
        let model = ContextFilesModel(runId: runId, client: client)
        await model.open(entry: sampleEntry, index: 1)
        #expect(
            model.opened
                == OpenedContextFile(
                    title: "Memory", name: "a.md", text: "abc", size: 900, truncated: true))
        #expect(client.reads == [ContextFileRequest(runId: runId, entry: "memory", index: 1)])
        #expect(model.sheetShown)
        model.close()
        #expect(!model.sheetShown)
    }

    @Test func openFailureShowsTheDaemonsText() async {
        let client = FakeFilesClient(
            file: .failure(AviaryError(.configInvalid, message: "The file changed.")))
        let model = ContextFilesModel(runId: runId, client: client)
        await model.open(entry: sampleEntry, index: 0)
        #expect(model.opened == nil)
        #expect(model.openError == "The file changed.")
        #expect(model.sheetShown)
    }

    @Test func aFileEntryWithNoNameTakesTheTitle() async {
        let entry = ContextEntryListing(
            id: "one", title: "Rules", base: .workspace, folder: false, status: .ok,
            files: [ContextFileItem(name: "", size: 3)])
        let model = ContextFilesModel(runId: runId, client: FakeFilesClient())
        await model.open(entry: entry, index: 0)
        #expect(model.opened?.name == "Rules")
    }

    @Test func aLateReplyIsDropped() async {
        let client = FakeFilesClient()
        client.holdFirstRead = true
        let model = ContextFilesModel(runId: runId, client: client)
        let first = Task { await model.open(entry: sampleEntry, index: 0) }
        while !client.isHolding { await Task.yield() }
        // The person closes the sheet; the old reply must not open it again.
        model.close()
        client.release()
        await first.value
        #expect(model.opened == nil)
        #expect(!model.sheetShown)
    }

    @Test func aNewerOpenWinsOverAnOlderOne() async {
        let client = FakeFilesClient()
        client.holdFirstRead = true
        let model = ContextFilesModel(runId: runId, client: client)
        let first = Task { await model.open(entry: sampleEntry, index: 0) }
        while !client.isHolding { await Task.yield() }
        client.file = .success(ContextFileReply(text: "second", size: 6, truncated: false))
        await model.open(entry: sampleEntry, index: 1)
        client.file = .success(ContextFileReply(text: "first", size: 5, truncated: false))
        client.release()
        await first.value
        #expect(model.opened?.text == "second")
        #expect(model.opened?.name == "a.md")
    }
}
