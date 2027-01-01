import AviaryKit
import Foundation
import Testing

@testable import AviaryChanges

@Suite struct ActionLockTests {
    /// The clocks, the setting and the log of one test.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var now = ActionLock.Time(passed: .zero, awake: .zero)
        private var length: Int
        private var kept: [ActionLockNote] = []
        private var logFails = false

        init(minutes: Int) { length = minutes }

        func wait(_ seconds: Int, asleep: Bool = false) {
            lock.withLock {
                now.passed += .seconds(seconds)
                if !asleep { now.awake += .seconds(seconds) }
            }
        }
        func set(minutes: Int) { lock.withLock { length = minutes } }
        func breakLog() { lock.withLock { logFails = true } }
        var notes: [ActionLockNote] { lock.withLock { kept } }

        func make(_ checker: FakeDeleteAuthorization = FakeDeleteAuthorization()) -> ActionLock {
            ActionLock(
                checker: checker, minutes: { self.lock.withLock { self.length } },
                time: { self.lock.withLock { self.now } },
                note: { change in
                    try self.lock.withLock {
                        if self.logFails { throw AviaryError(.internal, message: "no log") }
                        self.kept.append(change)
                    }
                })
        }
    }

    private let form = FakeDeleteAuthorization.granted

    @Test func aNewLockIsClosed() async {
        let lock = World(minutes: 5).make()
        #expect(await !lock.admits(nil))
        #expect(await lock.secondsLeft() == 0)
    }

    @Test func zeroMinutesAsksForEachAction() async {
        let world = World(minutes: 0)
        let lock = world.make()
        #expect(await lock.admits(form))
        #expect(await !lock.admits(nil))
        #expect(world.notes.isEmpty)
    }

    @Test func onePasswordIsGoodForFiveMinutesAndUseDoesNotMakeThemMore() async {
        let world = World(minutes: 5)
        let lock = world.make()
        #expect(await lock.admits(form))
        #expect(await lock.secondsLeft() == 300)
        world.wait(200)
        #expect(await lock.admits(nil))
        // The same authorisation again is no new password.
        #expect(await lock.admits(form))
        world.wait(99)
        #expect(await lock.admits(nil))
        world.wait(1)
        #expect(await !lock.admits(nil))
        #expect(await lock.admits(form))
        #expect(await !lock.admits(nil))
        #expect(world.notes == [.opened(minutes: 5)])
    }

    @Test(arguments: [
        Data(), Data(repeating: 0xA5, count: 31), Data(repeating: 0, count: 32),
    ])
    func aBadFormIsRefusedAlsoWhileTheLockIsOpen(_ bad: Data) async {
        let lock = World(minutes: 5).make()
        #expect(await !lock.admits(bad))
        #expect(await lock.secondsLeft() == 0)
        #expect(await lock.admits(form))
        #expect(await !lock.admits(bad))
    }

    @Test func thePersonClosesIt() async {
        let world = World(minutes: 5)
        let lock = world.make()
        #expect(await lock.admits(form))
        await lock.close(byPerson: true)
        await lock.close(byPerson: true)
        #expect(await !lock.admits(nil))
        // What is left of the old authorisation does not open it again.
        #expect(await lock.admits(form))
        #expect(await !lock.admits(nil))
        #expect(world.notes == [.opened(minutes: 5), .closed(byPerson: true)])
    }

    @Test func sleepClosesIt() async {
        let world = World(minutes: 5)
        let lock = world.make()
        #expect(await lock.admits(form))
        world.wait(20, asleep: true)
        #expect(await !lock.admits(nil))
        #expect(world.notes == [.opened(minutes: 5), .closed(byPerson: false)])
    }

    @Test func aShorterTimeCutsItAndALongerOneDoesNotStretchIt() async {
        let world = World(minutes: 5)
        let lock = world.make()
        #expect(await lock.admits(form))
        world.set(minutes: 60)
        #expect(await lock.secondsLeft() == 300)
        world.wait(90)
        world.set(minutes: 1)
        #expect(await !lock.admits(nil))
    }

    @Test func anOpeningTheLogDoesNotKeepDoesNotHappen() async {
        let world = World(minutes: 5)
        world.breakLog()
        let lock = world.make()
        #expect(await lock.admits(form))
        #expect(await !lock.admits(nil))
    }

    @Test func theDeleteGoesOnWithoutAPasswordOnlyWhileItIsOpen() async throws {
        let f = try await ServiceFixture()
        let lock = World(minutes: 5).make()
        let service = ChangeService(
            data: f.data, database: f.database, helper: nil, forbidden: [],
            clock: { Date().epochMicroseconds }, faults: ApplyFaults(), lock: lock)
        let plain = DeleteRunRequest(runId: f.run.rawValue, authorization: nil)
        #expect(await lock.admits(form))
        await lock.close(byPerson: true)
        await #expect(throws: AviaryError.self) { try await service.deleteRun(plain) }
        let open = World(minutes: 5).make()
        let opened = ChangeService(
            data: f.data, database: f.database, helper: nil, forbidden: [],
            clock: { Date().epochMicroseconds }, faults: ApplyFaults(), lock: open)
        #expect(await open.admits(form))
        _ = try await opened.deleteRun(plain)
    }
}
