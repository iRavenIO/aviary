import Dispatch
import Testing

/// Runs a test on threads of its own. Swift gives all tests together as many shared threads as the Mac has cores. A
/// test that holds one while it waits for another task can wait for ever, because that task gets no thread.
public struct OwnThreads: SuiteTrait, TestTrait, TestScoping {
    public var isRecursive: Bool { true }

    public func provideScope(
        for test: Test, testCase: Test.Case?, performing body: @Sendable () async throws -> Void
    ) async throws {
        try await withTaskExecutorPreference(Self.executor, operation: body)
    }

    /// For a task that a test starts beside itself: `Task(executorPreference: OwnThreads.executor)`.
    public static let executor: any TaskExecutor = Executor()

    private final class Executor: TaskExecutor {
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            // A queue for each job: a concurrent queue gives at most 64 threads, and more tests than that block at once.
            DispatchQueue(label: "aviary.tests.own-threads").async {
                job.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }
}

extension Trait where Self == OwnThreads {
    /// The test blocks a thread while it waits.
    public static var ownThreads: Self { Self() }
}

/// Waits for `time`, in a cancelled task too. `Task.sleep` returns there at once, and a loop around it then never lets
/// its thread go.
public func steadyPause(_ time: Duration) async {
    await Task { try? await Task.sleep(for: time) }.value
}
