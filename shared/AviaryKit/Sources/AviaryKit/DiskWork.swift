import Dispatch

/// Where a task runs that works on the disk or waits for a program: `Task.detached(executorPreference: DiskWork.executor)`.
/// Swift has as many shared threads as the Mac has cores, and work that waits must not hold one: everything else of
/// the service would wait with it.
public enum DiskWork {
    public static let executor: any TaskExecutor = Executor()

    private final class Executor: TaskExecutor {
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            DispatchQueue.global().async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }
}
