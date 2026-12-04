import Foundation
import Testing

@testable import AviaryAppCore

/// Holds a supervisor for a closure that is made before the supervisor exists.
final class SupervisorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: DaemonSupervisor?
    private var task: Task<Void, Never>?

    func set(_ supervisor: DaemonSupervisor) { lock.withLock { held = supervisor } }

    /// Starts `shutdown()` once, beside the caller.
    func shutDownOnce() {
        lock.withLock {
            guard task == nil, let held else { return }
            task = Task { try? await held.shutdown() }
        }
    }

    func waitForShutdown() async { await lock.withLock { task }?.value }
}

@Suite("Faults the review of M6 found")
struct ReviewFixTests {
    @Test func aQuitDuringTheStartLeavesNoJob() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let box = SupervisorBox()
        let s = f.supervisor(hello: {
            box.shutDownOnce()
            try? await Task.sleep(nanoseconds: 20_000_000)
            return false
        })
        box.set(s)
        await #expect(throws: SupervisorError.closed) { try await s.start() }
        await box.waitForShutdown()
        #expect(f.runner.loaded == false)
        #expect(f.runner.calls.filter { $0.dropFirst().first == "bootstrap" }.count == 1)
    }

    @Test func aFailedBootstrapThatLeftTheJobIsBootedOutAtShutdown() async throws {
        let f = try Fixture()
        defer { f.remove() }
        f.runner.bootstrapStatus = 5
        let s = f.supervisor()
        await #expect(throws: SupervisorError.bootstrapFailed("boom")) { try await s.start() }
        f.runner.loaded = true
        try await s.shutdown()
        #expect(f.runner.loaded == false)
    }

    @Test func aRootThatDiffersOnlyInLetterCaseIsRefused() throws {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots.resolve(
                environment: ["AVIARY_ROOT": "/Users/someone/.AVIARY"], home: home)
        }
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots.resolve(
                environment: [
                    "AVIARY_DATA_ROOT": "/Users/someone/library/application support/AVIARY/x"
                ], home: home)
        }
    }

    @Test func aRootThatIsNotAFullPathIsRefused() throws {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        for value in ["relative", "~/somewhere", "./x"] {
            #expect(throws: PreviewRoots.Refusal.self) {
                try PreviewRoots.resolve(environment: ["AVIARY_ROOT": value], home: home)
            }
        }
    }
}
