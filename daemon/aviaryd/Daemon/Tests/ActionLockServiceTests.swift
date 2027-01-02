import AviaryChanges
import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryConfig
@testable import aviaryd

/// The calls of the lock over a real settings file, policy file and installation log.
@Suite struct ActionLockServiceTests {
    private struct Checker: DeleteAuthorizationChecking {
        func holdsRight(_ right: String, form: Data) -> Bool {
            right == DeleteRunRequest.adminRight && form == ActionLockServiceTests.form
        }
    }

    static let form = Data(repeating: 0xA5, count: 32)

    private struct World {
        let box: DaemonSandbox
        let root: ConfigRoot
        let database: AviaryDatabase
        let service: LiveActionLock

        init() throws {
            box = try DaemonSandbox()
            root = ConfigRoot(path: box.sandbox.root)
            try? FileManager.default.removeItem(atPath: root.globalFilePath)
            let home = URL(fileURLWithPath: box.sandbox.home).appendingPathComponent("data")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let database = try AviaryDatabase(folder: DataFolder.open(home: home))
            self.database = database
            let store = ConfigStore(
                homeDirectory: box.sandbox.home, root: root,
                fileSystem: LocalConfigStoreFileSystem(), physicalMemory: 16 << 30,
                clock: { Date() })
            let loader = store.loader
            let note: @Sendable (ActionLockNote) async throws -> Void = {
                try await LiveActionLock.log($0, in: database)
            }
            service = LiveActionLock(
                lock: ActionLock(
                    checker: Checker(),
                    minutes: {
                        LiveActionLock.minutes(
                            in: loader.load(), resolver: RunConfigResolver(loader: loader))
                    }, note: note),
                store: store, root: root, note: note)
        }

        func policy(_ text: String) throws {
            try ("schema: 1\nkind: Policy\nid: acme\nversion: 1\n" + text).write(
                toFile: root.path + "/" + ConfigRoot.policyFileName, atomically: true,
                encoding: .utf8)
        }

        func set(_ minutes: Int, _ form: Data? = nil) async throws -> ActionLockState {
            try await service.answer(
                ActionLockRequest(.setMinutes, minutes: minutes, authorization: form))
        }

        func changes() async throws -> [String] {
            try await database.read { db in
                try InstallLog.entries(in: db).filter { $0.kind == .lock }.map {
                    String(decoding: $0.body, as: UTF8.self)
                }
            }
        }
    }

    @Test func itOpensWithThePasswordAndClosesByHand() async throws {
        let world = try World()
        let first = try await world.service.answer(ActionLockRequest(.state))
        #expect(first == ActionLockState(secondsLeft: 0, minutes: 5))
        await #expect(throws: AviaryError.self) {
            try await world.service.answer(ActionLockRequest(.unlock))
        }
        await #expect(throws: AviaryError.self) {
            try await world.service.answer(
                ActionLockRequest(.unlock, authorization: Data(repeating: 0, count: 32)))
        }
        let open = try await world.service.answer(
            ActionLockRequest(.unlock, authorization: Self.form))
        #expect(open.isOpen && open.minutes == 5 && (1...300).contains(open.secondsLeft))
        #expect(try await !world.service.answer(ActionLockRequest(.lock)).isOpen)
        let kept = try await world.changes()
        #expect(kept.count == 2)
        #expect(kept[0].contains("\"change\":\"opened\"") && kept[0].contains("\"minutes\":5"))
        #expect(kept[1].contains("\"by\":\"person\""))
    }

    @Test func aLongerTimeNeedsThePasswordAndAShorterOneDoesNot() async throws {
        let world = try World()
        await #expect(throws: AviaryError.self) { try await world.set(15) }
        await #expect(throws: AviaryError.self) { try await world.set(61, Self.form) }
        #expect(!FileManager.default.fileExists(atPath: world.root.globalFilePath))
        #expect(try await world.set(0).minutes == 0)
        let text = try String(contentsOfFile: world.root.globalFilePath, encoding: .utf8)
        #expect(text.contains("unlockMinutes: 0"))
        await #expect(throws: AviaryError.self) {
            try await world.service.answer(ActionLockRequest(.unlock, authorization: Self.form))
        }
        #expect(try await world.set(15, Self.form).minutes == 15)
        #expect(try await world.changes().count == 2)
    }

    @Test func thePolicyLimitsOrSetsTheTime() async throws {
        let world = try World()
        try world.policy("allow:\n  app.unlockMinutes: { max: 2 }\n")
        let limited = try await world.service.answer(ActionLockRequest(.state))
        #expect(limited.minutes == 2 && limited.maximum == 2 && !limited.isManaged)
        await #expect(throws: AviaryError.self) { try await world.set(15, Self.form) }
        try world.policy("force:\n  app:\n    unlockMinutes: 0\n")
        let forced = try await world.service.answer(ActionLockRequest(.state))
        #expect(forced.minutes == 0 && forced.isManaged)
        await #expect(throws: AviaryError.self) { try await world.set(1, Self.form) }
    }

    @Test func aBrokenFileAsksEachTime() async throws {
        let world = try World()
        try "schema: 1\nkind: Global\napp: [".write(
            toFile: world.root.globalFilePath, atomically: true, encoding: .utf8)
        #expect(try await world.service.answer(ActionLockRequest(.state)).minutes == 0)
    }
}
