import Foundation
import Synchronization
import Testing

@testable import AviaryImages

@Suite(.timeLimit(.minutes(1))) struct BuildQueueTests {
    @Test func oneSlotGivesBuildsOutFirstInFirstOut() async throws {
        let queue = BuildQueue()
        #expect(queue.slots == 1)
        #expect(await queue.acquire())
        let order = Mutex<[Int]>([])
        var tasks: [Task<Void, Never>] = []
        for number in 1...3 {
            tasks.append(
                Task {
                    guard await queue.acquire() else { return }
                    order.withLock { $0.append(number) }
                    await queue.release()
                })
            // Each waiter joins before the next one.
            #expect(await eventually { await queue.waitingCount == number })
        }
        #expect(order.withLock { $0 }.isEmpty, "nobody passes the build that holds the slot")
        await queue.release()
        for task in tasks { await task.value }
        #expect(order.withLock { $0 } == [1, 2, 3])
        #expect(await queue.runningCount == 0)
    }

    @Test func aCancelledWaiterGetsNoSlotAndKeepsNoPlace() async throws {
        let queue = BuildQueue()
        #expect(await queue.acquire())
        let waiter = Task { await queue.acquire() }
        #expect(await eventually { await queue.waitingCount == 1 })
        waiter.cancel()
        #expect(await waiter.value == false)
        #expect(await queue.waitingCount == 0)
        #expect(await queue.runningCount == 1)
        await queue.release()
        #expect(await queue.runningCount == 0)
        #expect(await queue.acquire(), "the slot is free again")
    }

    @Test func aTaskCancelledBeforeItWaitsGetsNoSlot() async throws {
        let queue = BuildQueue()
        #expect(await queue.acquire())
        let waiter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await queue.acquire()
        }
        #expect(await waiter.value == false)
        #expect(await queue.waitingCount == 0)
    }
}
