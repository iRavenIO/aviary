import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Lets a fake delete reach the model it belongs to.
@MainActor private final class ModelHolder {
    var model: ClearRunsModel?
}

/// "Delete all ended runs" (ruling H6). The delete is a fake; nothing real is deleted.
@MainActor
@Suite struct ClearRunsModelTests {
    private func sized(_ id: String, _ state: RunState, _ bytes: Int64?) -> RunSummary {
        var summary = run(id, state)
        summary.diskBytes = bytes
        return summary
    }

    private var mixed: [RunSummary] {
        [
            run("live", .running), run("a", .completed), run("q", .queued),
            run("b", .failed), run("s", .starting), run("p", .paused), run("c", .interrupted),
        ]
    }

    @Test func onlyEndedRunsAreSentInOrder() async {
        var sent: [String] = []
        var refreshed = 0
        let model = ClearRunsModel(delete: { sent.append($0) }, refresh: { refreshed += 1 })
        await model.clear(mixed)
        #expect(sent == ["a", "b", "c"])
        #expect(!sent.contains { ["live", "q", "s", "p"].contains($0) })
        #expect(refreshed == 1)
        #expect(model.phase == .finished(deleted: 3, failed: 0, firstError: nil))
        #expect(model.statusText == "Deleted 3 ended runs.")
    }

    @Test func aFailureDoesNotStopTheRest() async {
        var sent: [String] = []
        let model = ClearRunsModel(delete: { id in
            sent.append(id)
            if id == "a" { throw ClearRunsFailure("The apply was interrupted.") }
            if id == "c" { throw AviaryError(.internal, message: "second") }
        })
        await model.clear(mixed)
        #expect(sent == ["a", "b", "c"])
        #expect(
            model.phase
                == .finished(deleted: 1, failed: 2, firstError: "The apply was interrupted."))
        #expect(model.statusText == "Deleted 1 ended run. 2 failed: The apply was interrupted.")
    }

    @Test func aSecondStartWhileWorkingIsIgnored() async {
        var sent: [String] = []
        var progress: [ClearRunsModel.Phase] = []
        let holder = ModelHolder()
        let runs = [run("a", .completed), run("b", .completed)]
        let model = ClearRunsModel(delete: { id in
            sent.append(id)
            guard let model = holder.model else { return }
            progress.append(model.phase)
            #expect(model.isWorking)
            // A second start while the first works: it must do nothing.
            await model.clear(runs)
        })
        holder.model = model
        await model.clear(runs)
        #expect(sent == ["a", "b"])
        #expect(progress == [.working(done: 0, total: 2), .working(done: 1, total: 2)])
        #expect(model.phase == .finished(deleted: 2, failed: 0, firstError: nil))
        #expect(!model.isWorking)
    }

    @Test func progressText() async {
        var texts: [String?] = []
        let holder = ModelHolder()
        let model = ClearRunsModel(delete: { _ in texts.append(holder.model?.statusText) })
        holder.model = model
        await model.clear([run("a", .failed), run("b", .completed), run("c", .completed)])
        #expect(texts == ["Deleting 1 of 3", "Deleting 2 of 3", "Deleting 3 of 3"])
    }

    @Test func theResultToneFollowsTheOutcome() async {
        let holder = ModelHolder()
        var seen: [ActionTone?] = []
        let model = ClearRunsModel(delete: { id in
            seen.append(holder.model?.resultTone)
            if id == "b" { throw ClearRunsFailure("Busy.") }
        })
        holder.model = model
        #expect(model.resultTone == nil)
        await model.clear([run("a", .completed)])
        #expect(model.resultTone == .success)
        await model.clear([run("a", .completed), run("b", .failed)])
        #expect(model.resultTone == .failure)
        // While working there is no result yet.
        #expect(seen == [nil, nil, nil])
    }

    @Test func anEmptyListDoesNothing() async {
        var sent: [String] = []
        var refreshed = 0
        let model = ClearRunsModel(delete: { sent.append($0) }, refresh: { refreshed += 1 })
        await model.clear([])
        await model.clear([run("live", .running), run("p", .paused)])
        #expect(sent.isEmpty)
        #expect(refreshed == 0)
        #expect(model.phase == .idle)
        #expect(model.statusText == nil)
        #expect(model.resultTone == nil)
    }

    @Test func summaryCountsEndedRunsAndTheirSpace() {
        #expect(ClearRunsModel.summary([]) == "No ended runs.")
        #expect(ClearRunsModel.summary([run("live", .running)]) == "No ended runs.")
        let all = [
            sized("live", .running, 9_000_000), sized("a", .completed, 1024),
            sized("b", .failed, 2048),
        ]
        #expect(ClearRunsModel.endedRuns(all).map(\.id) == ["a", "b"])
        #expect(ClearRunsModel.space(all).bytes == 3072)
        #expect(ClearRunsModel.space(all).unmeasured == 0)
        #expect(ClearRunsModel.summary(all) == "2 ended runs use \(Formatting.byteSize(3072)).")
        let partly = all + [sized("c", .completed, nil)]
        #expect(
            ClearRunsModel.summary(partly)
                == "3 ended runs use at least \(Formatting.byteSize(3072)). 1 not measured yet.")
        #expect(
            ClearRunsModel.summary([sized("c", .completed, nil)])
                == "1 ended run, size not measured yet.")
    }

    @Test func confirmationSaysWhatGoes() {
        #expect(ClearRunsModel.confirmTitle(20) == "Delete 20 ended runs?")
        let text = ClearRunsModel.confirmMessage(20)
        #expect(text.contains("record"))
        #expect(text.contains("changes not yet applied"))
        #expect(text.contains("checkpoints"))
        #expect(text.contains("cannot be undone"))
    }
}
