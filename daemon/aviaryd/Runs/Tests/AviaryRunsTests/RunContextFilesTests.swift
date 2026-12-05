import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Rulings S6, S7, S9 of the context plan: `contextFiles` and `readContextFile` of the run
/// coordinator. The fake guest answers without the wire decode, so every daemon-side check
/// is exercised on its own.
@Suite struct RunContextFilesTests {
    static let files = [
        AgentContextFile(id: "memory", title: "Memory", base: .home, path: ".claude/CLAUDE.md"),
        AgentContextFile(
            id: "rules", title: "Rules", base: .workspace, path: ".claude/rules", folder: true),
    ]
    typealias Answers = @Sendable (HostControlMessage) -> [GuestControlMessage]

    /// The sleep of a world: the context time limit waits until `release` is true; everything
    /// else sleeps for real.
    final class Limit: Sendable {
        let released = Mutex(false)
        func release() { released.withLock { $0 = true } }
        var sleep: @Sendable (Duration) async throws -> Void {
            { duration in
                guard duration == ContextReadGate.limit else {
                    try await Task.sleep(for: duration)
                    return
                }
                while !self.released.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }
    }

    private func world(
        protocolNumber: Int = 6, limit: Limit = Limit(), answers: Answers? = nil
    ) -> World {
        let w = World(
            stateTransfer: .seconds(11), sleep: limit.sleep,
            context: AgentDefinition.Context(files: Self.files))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        w.vms.script.withLock { $0.context = answers }
        return w
    }

    private func error<T>(
        _ body: () async throws(AviaryError) -> T
    ) async -> AviaryError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    private func sentContextRequests(_ w: World) -> [HostControlMessage] {
        (w.vms.firstChannels?.sent ?? []).filter {
            switch $0 {
            case .contextList, .contextRead: true
            default: false
            }
        }
    }

    static let evilName = "a\u{1B}[31m\u{202E}gpj.md\u{2066}\u{85}\u{2028}\n"
    static let cleanName = "a\u{FFFD}[31m\u{FFFD}gpj.md\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}"

    // MARK: Listing

    /// Security negative test: control characters and bidi marks in a name from the guest are
    /// replaced; an entry the guest does not find is returned with that status.
    @Test func everyEntryIsListedAndNamesAreCleaned() async throws {
        let w = world { message in
            guard case .contextList(let list) = message else { return [] }
            if list.entry == "memory" {
                return [
                    .contextListed(
                        ContextListed(request: list.request, status: .notFound, files: []))
                ]
            }
            return [
                .contextListed(
                    ContextListed(
                        request: list.request, status: .ok,
                        files: [
                            ContextListedFile(name: Self.evilName, size: 5),
                            ContextListedFile(name: "plain.md", size: 0),
                        ]))
            ]
        }
        let id = try await w.startRunning().runId
        let reply = try await w.coordinator.contextFiles(runId: id)
        #expect(
            reply.entries == [
                ContextEntryListing(
                    id: "memory", title: "Memory", base: .home, folder: false, status: .notFound,
                    files: []),
                ContextEntryListing(
                    id: "rules", title: "Rules", base: .workspace, folder: true, status: .ok,
                    files: [
                        ContextFileItem(name: Self.cleanName, size: 5),
                        ContextFileItem(name: "plain.md", size: 0),
                    ]),
            ])
        let lists = sentContextRequests(w).compactMap { message -> ContextList? in
            if case .contextList(let list) = message { return list }
            return nil
        }
        #expect(lists.map(\.entry) == ["memory", "rules"])
        #expect(lists[0].request != lists[1].request)
        w.agentExits()
    }

    /// Security negative test: a listing over the limit is refused, with nothing of the guest
    /// in the error.
    @Test func aListingOverTheLimitIsRefused() async throws {
        let w = world { message in
            guard case .contextList(let list) = message else { return [] }
            let files = (0...GuestLimits.contextListFiles).map {
                ContextListedFile(name: "EVIL\($0)", size: 1)
            }
            return [.contextListed(ContextListed(request: list.request, status: .ok, files: files))]
        }
        let id = try await w.startRunning().runId
        let failure = await error { () async throws(AviaryError) in
            try await w.coordinator.contextFiles(runId: id)
        }
        #expect(failure?.message == ContextAnswers.invalidAnswer.message)
        #expect(failure?.message.contains("EVIL") == false)
        w.agentExits()
    }

    /// Security negative test (stage 3 review, M1): two names that are canonically equal but
    /// differ in bytes reach the client as two items, each with its own bytes.
    @Test func canonicallyEqualNamesStayTwoItems() async throws {
        let nfc = "\u{E9}.md"
        let nfd = "e\u{301}.md"
        let w = world { message in
            guard case .contextList(let list) = message else { return [] }
            let files =
                list.entry == "rules"
                ? [ContextListedFile(name: nfc, size: 1), ContextListedFile(name: nfd, size: 2)]
                : []
            return [.contextListed(ContextListed(request: list.request, status: .ok, files: files))]
        }
        let id = try await w.startRunning().runId
        let reply = try await w.coordinator.contextFiles(runId: id)
        let rules = try #require(reply.entries.first { $0.id == "rules" })
        #expect(rules.files.map { Array($0.name.utf8) } == [Array(nfc.utf8), Array(nfd.utf8)])
        #expect(rules.files.map(\.size) == [1, 2])
        w.agentExits()
    }

    /// Security negative test (stage 3 review, L4): a file entry's item has an empty name and
    /// a folder entry's items have names; any other shape is refused.
    @Test func theNameShapeFitsTheEntryKind() throws {
        let file = Self.files[0]
        let folder = Self.files[1]
        func listed(_ name: String) -> ContextListed {
            ContextListed(request: 1, status: .ok, files: [ContextListedFile(name: name, size: 1)])
        }
        #expect(throws: AviaryError.self) { try ContextAnswers.listing(file, listed("EVIL.md")) }
        #expect(throws: AviaryError.self) { try ContextAnswers.listing(folder, listed("")) }
        #expect(try ContextAnswers.listing(file, listed("")).files.count == 1)
        #expect(try ContextAnswers.listing(folder, listed("a.md")).files.count == 1)
    }

    /// Security negative test (stage 3 review, L2): invisible format characters are replaced
    /// in names and in text.
    @Test func formatCharactersAreReplaced() {
        let hidden: [Unicode.Scalar] = [
            "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{2064}", "\u{206A}", "\u{206F}",
            "\u{FEFF}", "\u{FFF9}", "\u{FFFB}", "\u{180E}", "\u{E0001}", "\u{E0020}", "\u{E007F}",
        ]
        for scalar in hidden {
            #expect(ContextAnswers.name("a\(scalar)b") == "a\u{FFFD}b", "\(scalar.value)")
            #expect(
                ContextAnswers.text(Array("a\(scalar)b".utf8)) == "a\u{FFFD}b", "\(scalar.value)")
        }
        // Neighbours stay.
        for scalar: Unicode.Scalar in ["\u{200A}", "\u{2010}", "\u{2065}", "\u{FFFC}", "\u{E0080}"]
        {
            #expect(!ContextAnswers.isUnsafe(scalar, keepLines: false), "\(scalar.value)")
        }
    }

    // MARK: Reading

    /// Security negative test: the text is UTF-8 with replacement and every control character
    /// but newline and tab, and every bidi mark, is replaced. `truncated` is the daemon's own.
    @Test func theTextIsCleaned() async throws {
        let bytes: [UInt8] =
            Array("\u{1B}]0;x\u{07}hi\n\tok\r\u{202E}\u{2028}\u{2069}\u{9B}".utf8) + [0xFF, 0x41]
        let w = world { message in
            guard case .contextRead(let read) = message else { return [] }
            return [
                .contextData(
                    ContextData(
                        request: read.request, status: .ok, size: 1000, data: bytes,
                        truncated: false))
            ]
        }
        let id = try await w.startRunning().runId
        let reply = try await w.coordinator.readContextFile(runId: id, entry: "rules", index: 3)
        #expect(
            reply.text
                == "\u{FFFD}]0;x\u{FFFD}hi\n\tok\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}A")
        #expect(reply.size == 1000)
        #expect(reply.truncated)
        guard case .contextRead(let sent) = sentContextRequests(w).last else {
            Issue.record("no contextRead sent")
            return
        }
        #expect(sent.entry == "rules")
        #expect(sent.index == 3)
        w.agentExits()
    }

    /// Security negative test: a `size` below the data's length is refused.
    @Test func aSizeBelowTheDataIsRefused() async throws {
        let w = world { message in
            guard case .contextRead(let read) = message else { return [] }
            return [
                .contextData(
                    ContextData(
                        request: read.request, status: .ok, size: 2, data: Array("EVIL".utf8),
                        truncated: false))
            ]
        }
        let id = try await w.startRunning().runId
        let failure = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(failure?.message == ContextAnswers.invalidAnswer.message)
        w.agentExits()
    }

    /// Security negative test: data over 256 KiB is refused.
    @Test func dataOverTheLimitIsRefused() async throws {
        let count = GuestLimits.contextDataBytes + 1
        let w = world { message in
            guard case .contextRead(let read) = message else { return [] }
            return [
                .contextData(
                    ContextData(
                        request: read.request, status: .ok, size: count,
                        data: [UInt8](repeating: 0x41, count: count), truncated: false))
            ]
        }
        let id = try await w.startRunning().runId
        let failure = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(failure?.message == ContextAnswers.invalidAnswer.message)
        w.agentExits()
    }

    /// Security negative test: an unasked answer, an answer with another number and an answer
    /// of the wrong kind are dropped and logged without the guest's text; the right one counts.
    @Test func unaskedAndWrongAnswersAreDropped() async throws {
        let w = world { message in
            guard case .contextRead(let read) = message else { return [] }
            return [
                .contextData(
                    ContextData(
                        request: read.request + 1, status: .ok, size: 4,
                        data: Array("EVIL".utf8), truncated: false)),
                .contextListed(ContextListed(request: read.request, status: .ok, files: [])),
                .contextData(
                    ContextData(
                        request: read.request, status: .ok, size: 2, data: Array("ok".utf8),
                        truncated: false)),
            ]
        }
        let id = try await w.startRunning().runId
        w.vms.firstChannels?.post(
            .contextData(
                ContextData(
                    request: 99, status: .ok, size: 4, data: Array("EVIL".utf8),
                    truncated: false)))
        let reply = try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        #expect(reply == ContextFileReply(text: "ok", size: 2, truncated: false))
        let drops = w.daemonLogLines.filter { $0.contains("context answer") }
        #expect(drops.count == 3)
        #expect(!w.daemonLogLines.contains { $0.contains("EVIL") })
        w.agentExits()
    }

    /// No answer within the limit ends the call with an error; the late answer is dropped and
    /// the next request is taken.
    @Test func noAnswerEndsTheCallAtTheLimit() async throws {
        let limit = Limit()
        let w = world(limit: limit)
        let id = try await w.startRunning().runId
        limit.release()
        let failure = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(failure?.message == "The VM did not answer within 10 seconds.")
        for _ in 0..<200 where sentContextRequests(w).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .contextRead(let late) = sentContextRequests(w).last else {
            Issue.record("no contextRead sent")
            return
        }
        w.vms.firstChannels?.post(
            .contextData(
                ContextData(request: late.request, status: .ok, size: 0, data: [], truncated: false)
            ))
        let next = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(next?.message == "The VM did not answer within 10 seconds.")
        w.agentExits()
    }

    /// One request per run: a second call while the first waits is refused, and the end of
    /// the run ends the first.
    @Test func aSecondCallWhilePendingIsRefused() async throws {
        let w = world()
        let id = try await w.startRunning().runId
        let coordinator = w.coordinator
        let first = Task { () async -> AviaryError? in
            do throws(AviaryError) {
                _ = try await coordinator.readContextFile(runId: id, entry: "memory", index: 0)
                return nil
            } catch {
                return error
            }
        }
        for _ in 0..<200 where sentContextRequests(w).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let second = await error { () async throws(AviaryError) in
            try await w.coordinator.contextFiles(runId: id)
        }
        #expect(second?.message.contains("in progress") == true)
        w.agentExits()
        #expect(await first.value?.message == "The run ended before the VM answered.")
    }

    // MARK: Refusals before asking

    @Test func aProtocol5GuestIsToldToRebuild() async throws {
        let w = world(protocolNumber: 5)
        let id = try await w.startRunning().runId
        let list = await error { () async throws(AviaryError) in
            try await w.coordinator.contextFiles(runId: id)
        }
        let read = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(list?.message == RunCoordinator.oldGuestContextMessage)
        #expect(read?.message == RunCoordinator.oldGuestContextMessage)
        #expect(sentContextRequests(w).isEmpty)
        w.agentExits()
    }

    @Test func aRunWithoutAVMIsRefused() async throws {
        let w = world()
        let unknown = RunID(generator: ULIDGenerator())
        let missing = await error { () async throws(AviaryError) in
            try await w.coordinator.contextFiles(runId: unknown)
        }
        #expect(missing?.code == .notFound)
        let id = try await w.startRunning().runId
        w.agentExits()
        for _ in 0..<200 where await w.coordinator.activeRuns.contains(id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let ended = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "memory", index: 0)
        }
        #expect(ended?.message.contains("ended") == true)
    }

    /// Security negative test: an entry the definition does not name and a number out of range
    /// are refused before anything is sent, and the entry is not echoed.
    @Test func anUnknownEntryAndIndex64AreRefusedBeforeAsking() async throws {
        let w = world { _ in
            Issue.record("asked the guest")
            return []
        }
        let id = try await w.startRunning().runId
        let entry = await error { () async throws(AviaryError) in
            try await w.coordinator.readContextFile(runId: id, entry: "../EVIL", index: 0)
        }
        #expect(entry?.code == .notFound)
        #expect(entry?.message.contains("EVIL") == false)
        for index in [64, -1] {
            let number = await error { () async throws(AviaryError) in
                try await w.coordinator.readContextFile(runId: id, entry: "memory", index: index)
            }
            #expect(number?.message == "The file number must be from 0 to 63.")
        }
        #expect(sentContextRequests(w).isEmpty)
        w.agentExits()
    }
}
