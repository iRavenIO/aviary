import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// K7: the Container images tab's model and the runs of a VM image. A fake client plays the
/// daemon; no test waits on the clock.
@MainActor @Suite struct ContainerImagesModelTests {
    static func image(_ repository: String, _ tag: String, size: Int64, used: Int64)
        -> ContainerImage
    {
        ContainerImage(
            repository: repository, tag: tag, digest: "sha256:" + String(repeating: "a", count: 64),
            sizeBytes: size, lastUsed: used)
    }

    static let alpine = image("library/alpine", "3.20", size: 8_000_000, used: 100)
    static let postgres = image("library/postgres", "16", size: 400_000_000, used: 300)
    static let redis = image("library/redis", "7", size: 40_000_000, used: 200)

    final class FakeClient: ContainerImagesClient, @unchecked Sendable {
        let lock = NSLock()
        var reply = ContainerImagesReply(images: [], totalBytes: 0)
        var failure: AviaryError?
        var removes: [RemoveContainerImageRequest] = []
        var clears = 0

        func containerImages() async throws -> ContainerImagesReply {
            try lock.withLock {
                if let failure { throw failure }
                return reply
            }
        }

        func removeContainerImage(repository: String, tag: String) async throws
            -> ContainerImagesReply
        {
            try lock.withLock {
                if let failure { throw failure }
                removes.append(RemoveContainerImageRequest(repository: repository, tag: tag))
                reply.images.removeAll { $0.repository == repository && $0.tag == tag }
                reply.totalBytes = reply.images.reduce(0) { $0 + $1.sizeBytes }
                return reply
            }
        }

        func clearContainerImages() async throws -> ContainerImagesReply {
            try lock.withLock {
                if let failure { throw failure }
                clears += 1
                reply = ContainerImagesReply(images: [], totalBytes: 0)
                return reply
            }
        }
    }

    static func client() -> FakeClient {
        let client = FakeClient()
        client.reply = ContainerImagesReply(
            images: [alpine, postgres, redis], totalBytes: 448_000_000)
        return client
    }

    @Test func loadSortsByLastUseNewestFirst() async {
        let model = ContainerImagesModel(client: Self.client())
        await model.load()
        #expect(model.loaded)
        #expect(
            model.images.map(\.repository) == [
                "library/postgres", "library/redis", "library/alpine",
            ])
        #expect(model.totalBytes == 448_000_000)
        #expect(model.error == nil)
    }

    @Test func sizeAgainstTheDefaultLimit() async {
        let model = ContainerImagesModel(client: Self.client())
        await model.load()
        #expect(model.limitGiB == GlobalSettingKey.defaultContainerCacheLimitGiB)
        #expect(model.limitBytes == 20 * 1_073_741_824)
        #expect(model.usedFraction > 0.02 && model.usedFraction < 0.03)
        #expect(model.sizeLine.hasSuffix("of 20 GiB"))
    }

    @Test func fractionStaysWithinZeroAndOne() {
        let model = ContainerImagesModel(client: nil, limitGiB: 1)
        model.setPreview(ContainerImagesReply(images: [], totalBytes: 5 * 1_073_741_824))
        #expect(model.usedFraction == 1)
        model.setPreview(ContainerImagesReply(images: [], totalBytes: -4))
        #expect(model.usedFraction == 0)
        #expect(ContainerImagesModel(client: nil, limitGiB: 0).limitGiB == 1)
    }

    @Test func removeSendsOneRequestAndTakesTheNewList() async {
        let client = Self.client()
        let model = ContainerImagesModel(client: client)
        await model.load()
        await model.remove(Self.redis)
        #expect(
            client.removes == [RemoveContainerImageRequest(repository: "library/redis", tag: "7")])
        #expect(!model.images.contains(Self.redis))
        #expect(model.notice == "Removed library/redis:7.")
        #expect(!model.working)
    }

    @Test func clearAllAsksFirst() async {
        let client = Self.client()
        let model = ContainerImagesModel(client: client)
        await model.load()
        await model.clearAll()
        #expect(client.clears == 0)
        #expect(model.images.count == 3)

        model.askClear()
        #expect(model.confirmingClear)
        model.cancelClear()
        await model.clearAll()
        #expect(client.clears == 0)

        model.askClear()
        await model.clearAll()
        #expect(client.clears == 1)
        #expect(model.images.isEmpty && model.totalBytes == 0)
        #expect(!model.confirmingClear)
        #expect(model.notice == "The container image cache is empty.")
    }

    @Test func clearAllOnAnEmptyCacheDoesNotAsk() {
        let model = ContainerImagesModel(client: FakeClient())
        model.askClear()
        #expect(!model.confirmingClear)
    }

    @Test func clearMessageCountsTheImages() async {
        let model = ContainerImagesModel(client: Self.client())
        await model.load()
        #expect(model.clearMessage.hasPrefix("3 images, "))
        #expect(model.clearMessage.contains("pulls it again"))
    }

    @Test func aRefusalIsOneSentence() async {
        let client = Self.client()
        client.failure = AviaryError(.internal, message: "The cache is busy\nnow")
        let model = ContainerImagesModel(client: client)
        await model.load()
        #expect(model.error == "The cache is busy now.")
        await model.remove(Self.alpine)
        #expect(model.notice == nil)
        #expect(model.error == "The cache is busy now.")
    }

    @Test func noClientDoesNothing() async {
        let model = ContainerImagesModel(client: nil)
        #expect(!model.hasClient)
        await model.load()
        await model.remove(Self.alpine)
        #expect(!model.loaded && model.error == nil)
    }

    @Test func nameIsOnePlainLine() {
        let odd = Self.image("evil/re\npo", "t\u{1B}ag", size: 1, used: 1)
        let name = ContainerImagesModel.name(odd)
        #expect(!name.contains("\n") && !name.contains("\u{1B}"))
    }

    // MARK: Runs of a VM image

    static func run(_ id: String, project: String, agent: String, state: RunState) -> RunSummary {
        RunSummary(
            id: id, projectId: project, agentId: agent, state: state, cwd: "/p", profile: "default")
    }

    @Test func runsOfABaseAndAProjectImage() {
        let runs = [
            Self.run("r1", project: "p1", agent: "claude-code", state: .running),
            Self.run("r2", project: "p2", agent: "claude-code", state: .completed),
            Self.run("r3", project: "p1", agent: "codex", state: .completed),
        ]
        let base = ImageSummary(kind: .base, agentId: "claude-code", version: 3, status: .ready)
        let project = ImageSummary(
            kind: .project, agentId: "claude-code", projectId: "p1", version: 1, status: .ready)
        let codexBase = ImageSummary(kind: .base, agentId: "droid", version: 1, status: .ready)
        #expect(VMImageRuns.text(base, runs: runs) == "2 runs, 1 active")
        #expect(VMImageRuns.text(project, runs: runs) == "1 run, 1 active")
        #expect(VMImageRuns.text(codexBase, runs: runs) == "None")
        #expect(VMImageRuns.runs(project, in: runs).map(\.id) == ["r1"])
    }
}
