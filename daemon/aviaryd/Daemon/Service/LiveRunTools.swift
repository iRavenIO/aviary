import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation

/// The per-run tool choice: reads or saves the MCP servers the
/// person switched off for one run. The choice is kept by `store` and read at the next start
/// of the run's agent.
struct LiveRunTools: RunToolsServing {
    let database: AviaryDatabase
    let store: any RunToolStoring

    func apply(_ request: RunToolsRequest) async throws(AviaryError) -> RunToolsReply {
        guard let id = RunID(rawValue: request.runId) else {
            throw AviaryError(.invalidState, message: "The tool choice is not valid.")
        }
        guard let names = request.disabledMcp else {
            return RunToolsReply(disabledMcp: store.disabledMcp(run: request.runId))
        }
        let run: Run?
        do {
            run = try await database.read { db in try db.run(id: id) }
        } catch {
            throw AviaryError(.internal, message: "The run could not be read.")
        }
        guard let run else { throw AviaryError(.notFound, message: "The run does not exist.") }
        switch run.state {
        case .completed, .failed, .interrupted:
            throw AviaryError(
                .invalidState,
                message: "The run has ended. Resume it first; the tools are chosen for a run "
                    + "that can start its agent again.")
        case .queued, .starting, .running, .paused: break
        }
        try store.save(run: request.runId, disabledMcp: names)
        return RunToolsReply(disabledMcp: names.sorted())
    }
}
