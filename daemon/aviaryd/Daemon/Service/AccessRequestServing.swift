import AviaryKit
import Foundation

/// The open access requests of the runs and their answers (next version plan, stage C). The
/// real book is plugged in by the task that writes it; the default knows no request.
protocol AccessRequestServing: Sendable {
    /// The open requests of one run, or of all runs when `run` is nil, oldest first.
    func open(run: RunID?) async -> [AccessRequest]
    /// Answers the open request `id` of the run and returns it, or nil when it is not open.
    func answer(run: RunID, id: String, answer: AccessAnswer) async throws(AviaryError)
        -> AccessRequest?
}

/// No request book yet: nothing is open, nothing can be answered.
struct NoAccessRequests: AccessRequestServing {
    func open(run: RunID?) async -> [AccessRequest] { [] }

    func answer(run: RunID, id: String, answer: AccessAnswer) async throws(AviaryError)
        -> AccessRequest?
    {
        nil
    }
}
