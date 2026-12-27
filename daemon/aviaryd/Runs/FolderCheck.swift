import AviaryKit
import AviaryWorkspace
import Foundation
import Synchronization

/// A folder check reads a whole tree and can take minutes, so it runs on a queue of its own:
/// neither the coordinator's actor nor the cooperative pool waits for it.
enum FolderCheck {
    private static let queue = DispatchQueue(
        label: "io.iraven.aviary.folder-check", qos: .userInitiated, attributes: .concurrent)

    /// Runs `work` off the caller. A cancelled caller, or a `FolderScanStop` of its own, ends
    /// the scan inside `work`, which then throws.
    static func run<T: Sendable>(
        _ work: @escaping @Sendable () throws(AviaryError) -> T
    ) async throws(AviaryError) -> T {
        let cancelled = StopFlag()
        let outer = FolderScanStop.requested
        let result: Result<T, AviaryError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    let stop: @Sendable () -> Bool = { cancelled.isSet || outer?() == true }
                    let result = FolderScanStop.$requested.withValue(stop) {
                        () -> Result<T, AviaryError> in
                        do throws(AviaryError) {
                            return .success(try work())
                        } catch {
                            return .failure(error)
                        }
                    }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelled.set()
        }
        return try result.get()
    }

    private final class StopFlag: Sendable {
        private let flag = Mutex(false)
        var isSet: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }
}
