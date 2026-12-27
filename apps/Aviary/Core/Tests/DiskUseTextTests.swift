import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The words for a run's real disk use and the model's call for it.
@MainActor
@Suite struct DiskUseTextTests {
    private static let mb: Int64 = 1_000_000
    private static let gb: Int64 = 1_000_000_000

    private func ended(_ id: String, bytes: Int64? = nil, apparent: Int64? = nil) -> RunSummary {
        var summary = run(id, .completed, started: 10)
        summary.diskBytes = bytes
        summary.diskApparentBytes = apparent
        return summary
    }

    // MARK: Text

    @Test func zeroBytes() {
        #expect(DiskUseText.info(bytes: 0, apparent: 0) == "At least 0 B")
        #expect(DiskUseText.caption(ended("r", bytes: 0, apparent: 0)) == "0 B")
    }

    @Test func sharedSizeNamesWhatFinderShows() {
        let text = DiskUseText.info(bytes: 12 * Self.mb, apparent: 4_724_464_025)
        #expect(
            text
                == "At least 12 MB. Finder may show 4.7 GB because most files are shared "
                + "with your project.")
    }

    @Test func finderSizeOnlyWhenLarger() {
        #expect(
            DiskUseText.info(bytes: 12 * Self.mb, apparent: 12 * Self.mb)
                == "At least 12 MB")
        #expect(
            DiskUseText.info(bytes: 12 * Self.mb, apparent: 3 * Self.mb)
                == "At least 12 MB")
        #expect(DiskUseText.info(bytes: 12 * Self.mb, apparent: nil) == "At least 12 MB")
        // Less than twice as large: some files, not most, are shared.
        #expect(
            DiskUseText.info(bytes: 3 * Self.gb, apparent: 4 * Self.gb)
                == "At least 3.0 GB. Finder may show 4.0 GB because some files are shared "
                + "with your project.")
    }

    @Test func unknownSize() {
        #expect(DiskUseText.info(bytes: nil, apparent: nil) == "Not measured yet")
        #expect(DiskUseText.caption(ended("r")) == nil)
    }

    @Test func infoRowsShowDiskUseAndCleanUp() {
        var summary = ended("r", bytes: 12 * Self.mb, apparent: 4_724_464_025)
        summary.cleanedAt = 50_000_000
        let rows = RunInfoRows.rows(
            for: summary, agentName: "Claude Code", stateWord: "Completed",
            changeText: "No changes", duration: nil)
        #expect(
            rows.first { $0.key == "Disk use" }?.value
                == "At least 12 MB. Finder may show 4.7 GB because most files are shared "
                + "with your project.")
        #expect(rows.first { $0.key == "Cleaned up" }?.value == "Working copy removed")
    }

    @Test func infoRowsOfAnUnmeasuredEndedRun() {
        let rows = RunInfoRows.rows(
            for: ended("r"), agentName: "Claude Code", stateWord: "Completed",
            changeText: "No changes", duration: nil)
        #expect(rows.first { $0.key == "Disk use" }?.value == "Not measured yet")
        #expect(!rows.contains { $0.key == "Cleaned up" })
    }

    @Test func liveRunHasNoDiskUseRow() {
        let rows = RunInfoRows.rows(
            for: run("r", .running, started: 10), agentName: "Claude Code",
            stateWord: "Running", changeText: "No changes", duration: nil)
        #expect(!rows.contains { $0.key == "Disk use" })
    }

    @Test func deleteMessageWithAMeasuredSize() {
        #expect(
            DiskUseText.deleteMessage(bytes: 12 * Self.mb)
                == AppModel.deleteConfirmation
                + "\n\nDeleting frees at least 12 MB. Space shared with other sessions of this "
                + "project is freed only when the last of them is deleted.")
    }

    @Test func deleteMessageWithoutASize() {
        #expect(DiskUseText.deleteMessage(bytes: nil) == AppModel.deleteConfirmation)
    }

    // MARK: Model and fake client

    @Test func modelAsksTheDaemonAndKeepsTheSize() async {
        let client = FakeClient()
        client.runs = [ended("r1")]
        client.diskUse = [
            "r1": RunDiskUseReply(
                runId: "r1", diskBytes: 5 * Self.mb, diskApparentBytes: Self.gb,
                measuredAt: 77)
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(await model.diskUse(of: "r1") == 5 * Self.mb)
        #expect(client.diskUseCalls == ["r1"])
        let kept = model.runs.first { $0.id == "r1" }
        #expect(kept?.diskBytes == 5 * Self.mb)
        #expect(kept?.diskApparentBytes == Self.gb)
        #expect(kept?.diskMeasuredAt == 77)
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func failedCallGivesNilAndNoError() async {
        let client = FakeClient()
        client.runs = [ended("r1")]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(await model.diskUse(of: "r1") == nil)
        #expect(client.diskUseCalls == ["r1"])
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func clientWithoutTheCallRefusesIt() async {
        struct Bare: DaemonClient {
            func hello() async throws -> DaemonInfo {
                DaemonInfo(protocolVersion: 1, daemonVersion: "0")
            }
            func listRuns() async throws -> [RunSummary] { [] }
            func listImages() async throws -> [ImageSummary] { [] }
            func stopRun(_ runId: String) async throws -> RunSummary {
                throw AviaryError(.notFound, message: "no run")
            }
        }
        await #expect(throws: AviaryError.self) { try await Bare().runDiskUse("r1") }
    }
}
