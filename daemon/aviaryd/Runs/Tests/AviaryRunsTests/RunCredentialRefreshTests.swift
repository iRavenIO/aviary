import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

// Premium plan ruling G5, amendment C53, task A4-R2: the refresher of a linked sign-in. No
// test reaches the Keychain or waits real time: the clock moves only when the refresher sleeps.

private let startTime = Date(timeIntervalSince1970: 1_900_000_000)
private let firstExpiry = startTime.addingTimeInterval(3600)

/// A clock that moves only when the refresher sleeps. The sleep after the first `budget` ones
/// throws, so the refresher ends there.
private final class FakeRefreshClock: Sendable {
    let time = Mutex(startTime)
    let sleeps = Mutex<[TimeInterval]>([])
    let budget: Int

    init(budget: Int) { self.budget = budget }

    var clock: LinkedCredentialRefresher.Clock {
        LinkedCredentialRefresher.Clock(
            now: { self.time.withLock { $0 } },
            sleep: { seconds in
                let count = self.sleeps.withLock { sleeps in
                    sleeps.append(seconds)
                    return sleeps.count
                }
                guard count <= self.budget else { throw CancellationError() }
                self.time.withLock { $0 = $0.addingTimeInterval(seconds) }
            })
    }
}

/// What one read of the linked item gives.
private enum ItemRead {
    case token(String, Date)
    case none
    case failure
}

/// A fake linked item: answers in order, then repeats the last answer. Keeps no strong
/// reference to a token it gave.
private final class FakeLinkedItem: Sendable {
    let answers: Mutex<[ItemRead]>
    let readTimes = Mutex<[Date]>([])
    let given = Mutex<[WeakSecret]>([])
    let clock: FakeRefreshClock

    init(_ answers: [ItemRead], clock: FakeRefreshClock) {
        self.answers = Mutex(answers)
        self.clock = clock
    }

    func read() throws(AviaryError) -> RunHostKeychain.Resolved {
        readTimes.withLock { $0.append(clock.time.withLock { $0 }) }
        let answer = answers.withLock { answers in
            answers.count > 1 ? answers.removeFirst() : answers[0]
        }
        switch answer {
        case .token(let text, let expiry):
            let secret: Secret
            do { secret = try Secret(text: text) } catch {
                throw AviaryError(.internal, message: "test token")
            }
            given.withLock { $0.append(WeakSecret(secret)) }
            return RunHostKeychain.Resolved(secret: secret, expiresAt: expiry)
        case .none:
            return RunHostKeychain.Resolved(
                secret: try! Secret(text: "sk-ant-oat01-NOEXPIRY"), expiresAt: nil)
        case .failure:
            throw AviaryError(
                .credentialMissing, message: "Open Claude Code on this Mac once, then try again.")
        }
    }
}

private final class WeakSecret: Sendable {
    nonisolated(unsafe) weak var secret: Secret?
    init(_ secret: Secret) { self.secret = secret }
}

/// What the refresher pushed and noticed.
private final class Pushes: Sendable {
    let sent = Mutex<[String]>([])
    let notices = Mutex(0)
    let fails: Bool
    /// The errors of the first pushes, in order; the pushes after them work.
    let refusals: Mutex<[AviaryError]>

    init(fails: Bool = false, refusals: [AviaryError] = []) {
        self.fails = fails
        self.refusals = Mutex(refusals)
    }

    func push(_ slot: String, _ secret: Secret) throws(AviaryError) {
        let text = secret.withBytes { String(decoding: $0, as: UTF8.self) }
        sent.withLock { $0.append("\(slot)=\(text)") }
        if fails {
            throw AviaryError(.internal, message: "av-injector did not take a control message.")
        }
        if let refusal = refusals.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
            throw refusal
        }
    }
}

@Suite("Run network gateway: the refresh of a linked sign-in")
struct RunCredentialRefreshTests {
    private static func run(
        _ answers: [ItemRead], budget: Int, pushes: Pushes = Pushes(),
        expiresAt: Date = firstExpiry
    ) async throws -> (FakeRefreshClock, FakeLinkedItem, Pushes) {
        let clock = FakeRefreshClock(budget: budget)
        let item = FakeLinkedItem(answers, clock: clock)
        let started = LinkedCredentialRefresher.start(
            slots: [
                LinkedCredentialRefresher.Slot(
                    name: "anthropic", expiresAt: expiresAt,
                    read: { () throws(AviaryError) in try item.read() })
            ],
            clock: clock.clock,
            push: { slot, secret throws(AviaryError) in try pushes.push(slot, secret) },
            notice: { pushes.notices.withLock { $0 += 1 } })
        let refresher = try #require(started)
        await refresher.ended()
        return (clock, item, pushes)
    }

    /// Nothing is read before five minutes ahead of the expiry.
    @Test func nothingIsReadBeforeTheMark() async throws {
        let (clock, item, pushes) = try await Self.run(
            [.token("sk-ant-oat01-NEW-1", firstExpiry.addingTimeInterval(3600))], budget: 0)
        #expect(clock.sleeps.withLock { $0 } == [3300])
        #expect(item.readTimes.withLock { $0 }.isEmpty)
        #expect(pushes.sent.withLock { $0 }.isEmpty)
        #expect(pushes.notices.withLock { $0 } == 0)
    }

    /// A later expiry is pushed once, the new expiry is kept, and no token stays held.
    @Test func aLaterExpiryIsPushedOnceAndNoTokenIsKept() async throws {
        let later = firstExpiry.addingTimeInterval(3 * 3600)
        let (clock, item, pushes) = try await Self.run(
            [.token("sk-ant-oat01-NEW-1", later)], budget: 1)
        let mark = firstExpiry.addingTimeInterval(-300)
        #expect(item.readTimes.withLock { $0 } == [mark])
        #expect(pushes.sent.withLock { $0 } == ["anthropic=sk-ant-oat01-NEW-1"])
        // The next wait goes to five minutes before the new expiry.
        #expect(clock.sleeps.withLock { $0 } == [3300, 3 * 3600])
        #expect(pushes.notices.withLock { $0 } == 0)
        #expect(item.given.withLock { $0.allSatisfy { $0.secret == nil } })
    }

    /// The same expiry is a miss: read again every 60 seconds, one notice only.
    @Test func theSameExpiryRetriesEveryMinuteWithOneNotice() async throws {
        let (clock, item, pushes) = try await Self.run(
            [.token("sk-ant-oat01-SAME", firstExpiry)], budget: 4)
        let mark = firstExpiry.addingTimeInterval(-300)
        #expect(clock.sleeps.withLock { $0 } == [3300, 60, 60, 60, 60])
        #expect(
            item.readTimes.withLock { $0 }
                == [0, 60, 120, 180].map { mark.addingTimeInterval($0) })
        #expect(pushes.sent.withLock { $0 }.isEmpty)
        #expect(pushes.notices.withLock { $0 } == 1)
    }

    /// A failed read, an earlier expiry and a token with no expiry are misses too.
    @Test(arguments: [0, 1, 2])
    func aFailedReadIsAMissToo(_ kind: Int) async throws {
        let answer: ItemRead =
            switch kind {
            case 0: .failure
            case 1: .token("sk-ant-oat01-OLD", firstExpiry.addingTimeInterval(-60))
            default: .none
            }
        let (clock, item, pushes) = try await Self.run([answer], budget: 3)
        #expect(clock.sleeps.withLock { $0 } == [3300, 60, 60, 60])
        #expect(item.readTimes.withLock { $0 }.count == 3)
        #expect(pushes.sent.withLock { $0 }.isEmpty)
        #expect(pushes.notices.withLock { $0 } == 1)
    }

    /// After a refresh worked, the next miss gives the notice again.
    @Test func theNoticeComesAgainAfterARefresh() async throws {
        let later = firstExpiry.addingTimeInterval(3600)
        let (clock, _, pushes) = try await Self.run(
            [.failure, .token("sk-ant-oat01-NEW-2", later), .failure], budget: 3)
        #expect(clock.sleeps.withLock { $0 } == [3300, 60, 3540, 60])
        #expect(pushes.sent.withLock { $0 } == ["anthropic=sk-ant-oat01-NEW-2"])
        #expect(pushes.notices.withLock { $0 } == 2)
    }

    /// A failed push ends the refresher: no read and no wait after it.
    @Test func aFailedPushEndsTheRefresher() async throws {
        let (clock, item, pushes) = try await Self.run(
            [.token("sk-ant-oat01-NEW-3", firstExpiry.addingTimeInterval(3600))], budget: 100,
            pushes: Pushes(fails: true))
        #expect(clock.sleeps.withLock { $0 } == [3300])
        #expect(item.readTimes.withLock { $0 }.count == 1)
        #expect(pushes.sent.withLock { $0 }.count == 1)
        // Review of A4-R2, point 1: giving up is never silent.
        #expect(pushes.notices.withLock { $0 } == 1)
    }

    /// Review of A4-R2, points 1 and 3: a token that ends within five minutes of the start is
    /// read at once; the push before the gateway runs is refused with `invalidState` and tried
    /// again every 60 seconds with a token read anew, with no notice, until it is taken.
    @Test func aPushBeforeTheGatewayRunsIsTriedAgainEveryMinute() async throws {
        let notRunning = AviaryError(
            .invalidState, message: "The run's network gateway is not running.")
        let soon = startTime.addingTimeInterval(120)
        let later = startTime.addingTimeInterval(4 * 3600)
        let (clock, item, pushes) = try await Self.run(
            [
                .token("sk-ant-oat01-TRY-1", later), .token("sk-ant-oat01-TRY-2", later),
                .token("sk-ant-oat01-TRY-3", later),
            ], budget: 2, pushes: Pushes(refusals: [notRunning, notRunning]), expiresAt: soon)
        #expect(
            item.readTimes.withLock { $0 }
                == [0, 60, 120].map { startTime.addingTimeInterval($0) })
        #expect(
            pushes.sent.withLock { $0 }
                == [
                    "anthropic=sk-ant-oat01-TRY-1", "anthropic=sk-ant-oat01-TRY-2",
                    "anthropic=sk-ant-oat01-TRY-3",
                ])
        // After the third push was taken, the wait goes to five minutes before `later`.
        let toNextMark: TimeInterval = 13_980
        #expect(clock.sleeps.withLock { $0 } == [60, 60, toNextMark])
        #expect(pushes.notices.withLock { $0 } == 0)
        // No token read during the refusals is held.
        #expect(item.given.withLock { $0.allSatisfy { $0.secret == nil } })
    }

    /// Review of A4-R2, point 1: a push refused for another reason than `invalidState`, such as
    /// an unknown slot, gives up after one notice.
    @Test func aPushRefusedForAnotherReasonGivesUpWithANotice() async throws {
        let unknown = AviaryError(.notFound, message: "No credential slot with that name.")
        let (clock, item, pushes) = try await Self.run(
            [.token("sk-ant-oat01-NEW-5", firstExpiry.addingTimeInterval(3600))], budget: 100,
            pushes: Pushes(refusals: [unknown]))
        #expect(clock.sleeps.withLock { $0 } == [3300])
        #expect(item.readTimes.withLock { $0 }.count == 1)
        #expect(pushes.notices.withLock { $0 } == 1)
    }

    /// The notice is a `system` event of the daemon in the run's trace. The database is in a
    /// temporary home, never the real data folder.
    @Test func theNoticeIsAppendedAsASystemEventOfTheDaemon() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-run-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let records = StoredRunRecords(database: database, now: { 7 })
        let run = RunID(generator: ULIDGenerator())
        let row = Run(
            id: run, projectId: "p-abc123", agentId: "claude-code", state: .running,
            cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            try db.insertRun(row)
        }
        try await records.recordHostNotice(run, .signInEndsSoon)
        let events = try await database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [run.rawValue])
        }
        try? await database.close()
        #expect(events.count == 1)
        let event = try #require(events.first)
        #expect(event.kind == .system)
        #expect(event.source == .hostVM)
        #expect(event.trust == .host)
        #expect(event.summary == RunHostNotice.signInEndsSoon.summary)
        let attrs: RecordJSON? = .object(["note": .string("sign-in-ends-soon")])
        #expect(event.attrs == attrs)
    }

    /// Cancel stops the refresher while it waits; nothing is read.
    @Test func cancelStopsIt() async throws {
        let clock = FakeRefreshClock(budget: 0)
        let item = FakeLinkedItem([.token("sk-ant-oat01-NEW-4", .distantFuture)], clock: clock)
        let pushes = Pushes()
        let waits = Mutex(0)
        let started = LinkedCredentialRefresher.start(
            slots: [
                LinkedCredentialRefresher.Slot(
                    name: "anthropic", expiresAt: firstExpiry,
                    read: { () throws(AviaryError) in try item.read() })
            ],
            clock: LinkedCredentialRefresher.Clock(
                now: { startTime },
                sleep: { _ in
                    waits.withLock { $0 += 1 }
                    // Ends only by cancellation; no real time is counted on.
                    try await Task.sleep(for: .seconds(86_400 * 365))
                }),
            push: { slot, secret throws(AviaryError) in try pushes.push(slot, secret) },
            notice: { pushes.notices.withLock { $0 += 1 } })
        let refresher = try #require(started)
        refresher.cancel()
        await refresher.ended()
        refresher.cancel()
        #expect(item.readTimes.withLock { $0 }.isEmpty)
        #expect(pushes.sent.withLock { $0 }.isEmpty)
        #expect(waits.withLock { $0 } <= 1)
    }

    @Test func noLinkedSlotStartsNoRefresher() {
        let refresher = LinkedCredentialRefresher.start(
            slots: [], push: { _, _ throws(AviaryError) in }, notice: {})
        #expect(refresher == nil)
    }

    @Test func theNoticeIsTheFixedSentence() {
        #expect(
            RunHostNotice.signInEndsSoon.summary
                == "The Claude Code sign-in on this Mac ends soon. Open Claude Code on this Mac once."
        )
        #expect(RunHostNotice.signInEndsSoon.note == "sign-in-ends-soon")
    }

    // MARK: The run's gateways

    private static func waitingClock() -> LinkedCredentialRefresher.Clock {
        LinkedCredentialRefresher.Clock(
            now: { startTime },
            sleep: { _ in try await Task.sleep(for: .seconds(86_400 * 365)) })
    }

    /// Only a run whose slot was read from a link gets a refresher, and the run's release
    /// cancels it.
    @Test func onlyALinkedRunGetsARefresherAndReleaseEndsIt() async throws {
        let r = try await RunHostKeychainTests.Rig()
        defer { Task { await r.rig.remove() } }
        r.gateways.refreshClock.withLock { $0 = Self.waitingClock() }
        try await r.storeMarker()
        try await r.store("anthropic-subscription", secret: Secret(text: "sk-ant-oat01-STORED-1"))
        r.mac.text.withLock { $0 = RunHostKeychainTests.item() }

        let stored = try await r.prepare("subscription")
        #expect(!r.gateways.hasRefresher(run: stored.run))

        let linked = try await r.prepare("claude-code-mac")
        #expect(r.gateways.hasRefresher(run: linked.run))
        // The start read the item once; the refresher reads nothing before its mark.
        #expect(r.mac.reads.withLock { $0 } == 1)
        await r.gateways.release(run: linked.run)
        #expect(!r.gateways.hasRefresher(run: linked.run))
        await r.gateways.release(run: stored.run)
    }
}
