import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryAppCore

/// Premium plan E6a: the golden image calls of the app, in the order of `aviary image golden`.
/// A fake client plays the daemon; no test waits on the clock.
@MainActor @Suite struct GoldenImagesModelTests {
    nonisolated static let root = "/Users/someone/project"
    nonisolated static let first = CustomImageID(rawValue: "cimg_01J00000000000000000000001")!
    nonisolated static let second = CustomImageID(rawValue: "cimg_01J00000000000000000000002")!
    nonisolated static let third = CustomImageID(rawValue: "cimg_01J00000000000000000000003")!
    nonisolated static let session = BuildID(rawValue: "build_01J00000000000000000000009")!

    static func image(
        _ id: CustomImageID, agent: String = "claude-code", tag: String?, version: String,
        path: String = root
    ) -> CustomImageSummary {
        CustomImageSummary(
            id: id, agentId: agent, projectId: "proj_1", projectPath: path,
            tag: tag.flatMap(CustomImageTag.init), version: version, sizeBytes: 1_500_000_000,
            createdAt: 1_700_000_000_000_000, inUse: false)
    }

    final class FakeClient: GoldenImagesClient, @unchecked Sendable {
        let lock = NSLock()
        var images: [CustomImageSummary] = []
        var statuses: [ImageSessionStatusReply] = [ImageSessionStatusReply(state: .ready)]
        var creates: [CreateCustomImageReply] = []
        var startError: AviaryError?
        var createError: AviaryError?
        var deleteError: AviaryError?
        var starts: [StartImageSessionRequest] = []
        var createRequests: [CreateCustomImageRequest] = []
        var cancelled: [BuildID] = []
        var renames: [RenameCustomImageTagRequest] = []
        var deletes: [CustomImageID] = []
        var choices: [SetCustomImageChoiceRequest] = []
        var shellCalls = 0
        var listCalls = 0
        var peers: [Int32] = []

        func read<T>(_ body: (FakeClient) -> T) -> T { lock.withLock { body(self) } }

        func listCustomImages(_ request: ListCustomImagesRequest) async throws
            -> [CustomImageSummary]
        {
            lock.withLock {
                listCalls += 1
                return images
            }
        }

        func startImageSession(_ request: StartImageSessionRequest) async throws
            -> ImageSessionStarted
        {
            try lock.withLock {
                starts.append(request)
                if let startError { throw startError }
                return ImageSessionStarted(
                    sessionId: GoldenImagesModelTests.session, state: .starting)
            }
        }

        func imageSessionStatus(_ sessionId: BuildID) async throws -> ImageSessionStatusReply {
            lock.withLock { statuses.count > 1 ? statuses.removeFirst() : statuses[0] }
        }

        func openImageSessionShell(_ sessionId: BuildID, rows: Int, columns: Int) async throws
            -> TerminalLink
        {
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
            lock.withLock {
                shellCalls += 1
                peers.append(fds[1])
            }
            return TerminalLink(handle: FileHandle(fileDescriptor: fds[0], closeOnDealloc: false))
        }

        func createCustomImage(_ request: CreateCustomImageRequest) async throws
            -> CreateCustomImageReply
        {
            try lock.withLock {
                createRequests.append(request)
                if let createError { throw createError }
                return creates.isEmpty ? CreateCustomImageReply() : creates.removeFirst()
            }
        }

        func cancelImageSession(_ sessionId: BuildID) async throws {
            lock.withLock { cancelled.append(sessionId) }
        }

        func renameCustomImageTag(_ request: RenameCustomImageTagRequest) async throws {
            lock.withLock { renames.append(request) }
        }

        func deleteCustomImage(_ imageId: CustomImageID) async throws {
            try lock.withLock {
                deletes.append(imageId)
                if let deleteError { throw deleteError }
            }
        }

        func setCustomImageChoice(_ request: SetCustomImageChoiceRequest) async throws {
            lock.withLock { choices.append(request) }
        }

        func endPeers() { for fd in read({ $0.peers }) { Darwin.close(fd) } }
    }

    /// Yields until `condition` holds. No time limit: the test run's own limit ends a hang.
    private func settle(_ condition: () -> Bool) async {
        while !condition() { await Task.yield() }
    }

    private func readySession(
        _ client: FakeClient, model: GoldenImagesModel
    ) async -> ImageSessionModel {
        #expect(model.startNew(projectRoot: Self.root, agentId: "claude-code"))
        let session = model.session!
        await session.start()
        #expect(session.phase == .ready)
        return session
    }

    // MARK: Requests

    @Test func newSendsTheStartRequestThenWaitsUntilReadyAndOpensTheShell() async {
        let client = FakeClient()
        client.statuses = [
            ImageSessionStatusReply(state: .starting), ImageSessionStatusReply(state: .ready),
        ]
        let model = GoldenImagesModel(client: client, pause: {})
        #expect(model.startNew(projectRoot: Self.root, agentId: "claude-code", tag: "py"))
        let session = model.session!
        await session.start()
        #expect(session.phase == .ready)
        #expect(session.sessionId == Self.session)
        let start = client.read { $0.starts }
        #expect(start.count == 1)
        #expect(start.first?.mode == .new)
        #expect(start.first?.tag?.rawValue == "py")
        #expect(start.first?.projectRoot == Self.root)
        #expect(session.tagDraft == "py")
        #expect(session.shellId != nil)
        await settle { client.read { $0.shellCalls } == 1 }
        await model.closeSession()
        client.endPeers()
    }

    @Test func editStartsFromTheImageAndKeepsItsTag() async {
        let client = FakeClient()
        let model = GoldenImagesModel(client: client, pause: {})
        let image = Self.image(Self.first, tag: "node", version: "v0.1.2")
        #expect(model.startEdit(image))
        #expect(model.session?.tagDraft == "node")
        await model.session?.start()
        let start = client.read { $0.starts.first }
        #expect(start?.mode == .edit)
        #expect(start?.sourceId == Self.first)
        #expect(start?.tag == nil)
        await model.closeSession()
        client.endPeers()
    }

    @Test func aBadTagOrRootIsRefusedBeforeAnyCall() async {
        let client = FakeClient()
        let model = GoldenImagesModel(client: client, pause: {})
        #expect(!model.startNew(projectRoot: Self.root, agentId: "claude-code", tag: "Bad Tag"))
        #expect(model.error == CustomImageTag.ruleMessage)
        #expect(!model.startNew(projectRoot: "relative/path", agentId: "claude-code"))
        #expect(model.error == CustomImageLimits.projectRootMessage)
        #expect(model.session == nil)
        #expect(client.read { $0.starts }.isEmpty)
    }

    @Test func theListIsGroupedPerAgentNewestFirst() async {
        let client = FakeClient()
        client.images = [
            Self.image(Self.first, tag: "py", version: "v0.1.2"),
            Self.image(Self.second, tag: "py", version: "v0.1.10"),
            Self.image(Self.third, agent: "codex", tag: nil, version: "v0.0.1"),
        ]
        let model = GoldenImagesModel(client: client)
        await model.load()
        #expect(model.loaded)
        #expect(
            model.agents(withBase: ["claude-code", "droid"]) == ["claude-code", "codex", "droid"])
        #expect(model.images(of: "claude-code").map(\.id) == [Self.second, Self.first])
        #expect(model.tags(projectPath: Self.root, agent: "claude-code").map(\.rawValue) == ["py"])
        #expect(GoldenImagesModel.versionOrder("v0.2.3") == (2, 3))
        #expect(GoldenImagesModel.versionOrder("2.3") == (-1, -1))
    }

    // MARK: Create

    @Test func foundFilesAreShownThenASecondCreateSendsTheFlag() async {
        let client = FakeClient()
        client.creates = [
            CreateCustomImageReply(foundFiles: ["/home/agent/.netrc", "/root/.aws/credentials\n"]),
            CreateCustomImageReply(imageId: Self.first, version: "v0.0.1"),
        ]
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        await session.create()
        #expect(session.phase == .foundFiles(["/home/agent/.netrc", "/root/.aws/credentials"]))
        #expect(client.read { $0.createRequests }.map(\.allowFoundFiles) == [false])
        await session.createAnyway()
        #expect(session.phase == .done(version: "v0.0.1", imageId: Self.first))
        let requests = client.read { $0.createRequests }
        #expect(requests.map(\.allowFoundFiles) == [false, true])
        #expect(requests.allSatisfy { $0.sessionId == Self.session })
        await model.closeSession()
        #expect(client.read { $0.cancelled }.isEmpty)
        #expect(model.notice == "Created the golden image v0.0.1.")
        #expect(model.session == nil)
        client.endPeers()
    }

    @Test func cancelAfterFoundFilesCancelsTheSession() async {
        let client = FakeClient()
        client.creates = [CreateCustomImageReply(foundFiles: ["/a"])]
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        await session.create()
        await model.closeSession()
        #expect(client.read { $0.createRequests }.count == 1)
        #expect(client.read { $0.cancelled } == [Self.session])
        #expect(session.phase == .cancelled)
        client.endPeers()
    }

    /// Negative: an Edit keeps the tag of its series; its field is not sent.
    @Test func anEditSendsNoTag() async {
        let client = FakeClient()
        client.creates = [CreateCustomImageReply(imageId: Self.second, version: "v0.1.3")]
        let model = GoldenImagesModel(client: client, pause: {})
        #expect(model.startEdit(Self.image(Self.first, tag: "py", version: "v0.1.2")))
        let session = model.session!
        #expect(!session.tagEditable)
        await session.start()
        session.tagDraft = "other"
        await session.create()
        #expect(client.read { $0.createRequests }.map(\.tag) == [nil])
        #expect(session.phase == .done(version: "v0.1.3", imageId: Self.second))
        await model.closeSession()
        client.endPeers()
    }

    /// Negative: a privilege fault refuses Create with no "anyway".
    @Test func aPrivilegeFaultRefusesWithNoAnyway() async {
        let client = FakeClient()
        client.creates = [
            CreateCustomImageReply(foundFiles: ["/a"], privilegeFault: "sudoers\u{7}")
        ]
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        await session.create()
        guard case .privilegeFault(let text) = session.phase else {
            Issue.record("no privilege fault: \(session.phase)")
            return
        }
        #expect(text.contains("root rights"))
        #expect(!text.contains("\u{7}"))
        await session.createAnyway()
        #expect(client.read { $0.createRequests }.count == 1)
        client.endPeers()
    }

    @Test func aTagTheRuleRefusesIsNotSent() async {
        let client = FakeClient()
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        session.tagDraft = "a..b"
        await session.create()
        #expect(session.tagError == CustomImageTag.ruleMessage)
        #expect(session.phase == .ready)
        #expect(client.read { $0.createRequests }.isEmpty)
        session.tagDraft = "py-3.12"
        client.creates = [CreateCustomImageReply(imageId: Self.first, version: "v0.1.0")]
        await session.create()
        #expect(client.read { $0.createRequests.first?.tag?.rawValue } == "py-3.12")
        client.endPeers()
    }

    // MARK: Errors

    @Test func errorsAreOneSentence() async {
        let client = FakeClient()
        client.startError = AviaryError(.capacity, message: "Not enough free space\nfor a session")
        let model = GoldenImagesModel(client: client, pause: {})
        #expect(model.startNew(projectRoot: Self.root, agentId: "claude-code"))
        await model.session?.start()
        #expect(model.session?.phase == .failed("Not enough free space for a session."))
        #expect(GoldenImagesModel.plain("a\u{1B}[31m\tb\r\n") == "a [31m b")
    }

    @Test func aSessionThatFailsToStartIsCancelled() async {
        let client = FakeClient()
        client.statuses = [
            ImageSessionStatusReply(state: .starting),
            ImageSessionStatusReply(state: .failed, message: "no space\n"),
        ]
        let model = GoldenImagesModel(client: client, pause: {})
        #expect(model.startNew(projectRoot: Self.root, agentId: "claude-code"))
        await model.session?.start()
        #expect(
            model.session?.phase == .failed("The golden image session could not start: no space."))
        #expect(client.read { $0.cancelled } == [Self.session])
        #expect(client.read { $0.shellCalls } == 0)
    }

    @Test func aFailedCreateCancelsTheSession() async {
        let client = FakeClient()
        client.createError = AviaryError(.internal, message: "The disk could not be hashed")
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        await session.create()
        #expect(session.phase == .failed("The disk could not be hashed."))
        #expect(client.read { $0.cancelled } == [Self.session])
        await model.closeSession()
        #expect(client.read { $0.cancelled } == [Self.session])
        client.endPeers()
    }

    // MARK: Cancel on close

    @Test func closingTheSheetCancelsTheSession() async {
        let client = FakeClient()
        let model = GoldenImagesModel(client: client, pause: {})
        let session = await readySession(client, model: model)
        await settle { client.read { $0.shellCalls } == 1 }
        await model.closeSession()
        #expect(session.phase == .cancelled)
        #expect(client.read { $0.cancelled } == [Self.session])
        #expect(session.shells.shells(of: session.shellKey).isEmpty)
        #expect(model.session == nil)
        #expect(client.read { $0.listCalls } == 1)
        client.endPeers()
    }

    @Test func closingWhileStartingCancelsOnceTheIdIsKnown() async {
        let client = FakeClient()
        client.statuses = [ImageSessionStatusReply(state: .starting)]
        let gate = AsyncStream<Void>.makeStream()
        let model = GoldenImagesModel(
            client: client, pause: { for await _ in gate.stream { break } })
        #expect(model.startNew(projectRoot: Self.root, agentId: "claude-code"))
        let session = model.session!
        let start = Task { await session.start() }
        await settle { session.sessionId != nil }
        await session.close()
        gate.continuation.yield()
        await start.value
        #expect(client.read { $0.cancelled } == [Self.session])
        #expect(client.read { $0.shellCalls } == 0)
        #expect(session.phase == .cancelled)
    }

    // MARK: Rename and delete

    @Test func renameSendsTheTagAndAnEmptyDraftRemovesIt() async {
        let client = FakeClient()
        let image = Self.image(Self.first, tag: "py", version: "v0.1.0")
        let model = GoldenImagesModel(client: client)
        model.beginRename(image)
        #expect(model.renameDraft == "py")
        model.renameDraft = "UPPER"
        await model.commitRename()
        #expect(model.error == CustomImageTag.ruleMessage)
        #expect(client.read { $0.renames }.isEmpty)
        model.renameDraft = "node"
        await model.commitRename()
        model.beginRename(image)
        model.renameDraft = ""
        await model.commitRename()
        let renames = client.read { $0.renames }
        #expect(renames.map(\.newTag?.rawValue) == ["node", nil])
        #expect(renames.allSatisfy { $0.imageId == Self.first })
        #expect(model.renaming == nil)
    }

    @Test func deleteWaitsForTheConfirm() async {
        let client = FakeClient()
        let image = Self.image(Self.first, tag: nil, version: "v0.0.1")
        let model = GoldenImagesModel(client: client)
        model.requestDelete(image)
        #expect(model.pendingDelete == image)
        model.cancelDelete()
        await model.confirmDelete()
        #expect(client.read { $0.deletes }.isEmpty)
        model.requestDelete(image)
        await model.confirmDelete()
        #expect(client.read { $0.deletes } == [Self.first])
        #expect(model.notice == "Deleted the golden image v0.0.1.")
    }

    /// Negative: the daemon's refusal of a version in use is shown as one sentence.
    @Test func aRefusedDeleteShowsTheReason() async {
        let client = FakeClient()
        client.deleteError = AviaryError(.invalidState, message: "A run uses this golden image")
        let model = GoldenImagesModel(client: client)
        model.requestDelete(Self.image(Self.first, tag: nil, version: "v0.0.1"))
        await model.confirmDelete()
        #expect(model.error == "A run uses this golden image.")
    }

    @Test func setChoiceSendsTheRequest() async {
        let client = FakeClient()
        let model = GoldenImagesModel(client: client)
        let tag = CustomImageTag("py")!
        #expect(await model.setChoice(.tag(tag), projectRoot: Self.root, agentId: "codex") == nil)
        #expect(client.read { $0.choices }.map(\.choice) == [.tag(tag)])
        #expect(
            await model.setChoice(.none, projectRoot: "rel", agentId: "codex")
                == CustomImageLimits.projectRootMessage)
    }
}
