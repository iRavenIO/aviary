import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private func missingBase() -> ImageSummary {
    ImageSummary(
        kind: .base, agentId: "claude-code", version: 0, status: .missing, baseState: .missing)
}

/// Ruling L8 of the wave 12 plan of M5: the app starts a base build by itself only when the
/// image list answers `images.autoRebuild` true.
@MainActor
@Suite struct AutoRebuildTests {
    private func client(autoRebuild: Bool) -> FakeClient {
        let client = FakeClient()
        client.autoRebuild = autoRebuild
        client.images = [missingBase()]
        client.baseBuildReply = .success(
            BuildStartReply(
                build: BuildSummary(
                    id: "b1", kind: .base, agentId: "claude-code", trigger: .manual,
                    state: .running),
                joined: false))
        client.buildLog = [
            "b1": BuildLogChunk(buildId: "b1", bytes: Data("x\n".utf8), nextOffset: 2, ended: true)
        ]
        return client
    }

    @Test func trueBuildsByItself() async {
        let client = client(autoRebuild: true)
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        for _ in 0..<200 where client.baseBuildCalls.isEmpty { await Task.yield() }
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls == ["claude-code"])
        #expect(model.autoRebuild)
        #expect(!model.showsAutoRebuildOff)
    }

    @Test func falseDoesNotBuild() async {
        let client = client(autoRebuild: false)
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.refresh()
        for _ in 0..<200 { await Task.yield() }
        await model.waitForBaseBuild()
        #expect(client.baseBuildCalls.isEmpty)
        #expect(!model.isBuilding)
        #expect(!model.autoRebuild)
        #expect(model.showsAutoRebuildOff)
        #expect(AppModel.autoRebuildOffText == "Automatic rebuild is off (images.autoRebuild).")
        // The button still builds.
        await model.buildBase()
        #expect(client.baseBuildCalls == ["claude-code"])
    }
}
