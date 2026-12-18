import AviaryKit
import AviaryRuns
import Foundation
import Synchronization

/// What the request book needs from the run coordinator for the Desktop run's folder requests
/// (desktop SSH plan, 9.4). The book is built before the coordinator, so the coordinator's
/// calls are set afterwards. Until they are set, no run is a Desktop run and Always stores
/// nothing, which refuses the request.
final class DesktopAccessHooks: Sendable {
    typealias Roots = @Sendable (_ run: RunID) async -> [String]?
    typealias Always = @Sendable (_ run: RunID, _ folder: String) async throws(AviaryError) -> Void

    private let state = Mutex<(roots: Roots?, always: Always?)>((nil, nil))

    func set(roots: @escaping Roots, always: @escaping Always) {
        state.withLock { $0 = (roots, always) }
    }

    /// The roots of `run` when it is the Desktop run, else nil.
    func roots(of run: RunID) async -> [String]? {
        guard let roots = state.withLock({ $0.roots }) else { return nil }
        return await roots(run)
    }

    /// Keeps `folder` as always writable for Desktop runs.
    func always(run: RunID, folder: String) async throws(AviaryError) {
        guard let always = state.withLock({ $0.always }) else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        try await always(run, folder)
    }
}
