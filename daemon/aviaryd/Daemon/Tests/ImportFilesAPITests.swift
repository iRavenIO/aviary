import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviaryd

/// `importFiles` over XPC (ruling I2, amendment C34, protocol 13): the handles cross, the
/// files land in the inbox, and every refusal of the API comes before the copy.
@Suite struct ImportFilesAPITests {
    /// A temporary share and source folder, never under the real data folders.
    final class Place: Sendable {
        let root: URL
        var share: URL { root.appendingPathComponent("share") }
        var inbox: URL { share.appendingPathComponent("inbox") }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-import-api-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("share"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func handle(_ name: String, _ text: String = "data") throws -> FileHandle {
            let url = root.appendingPathComponent("src/\(name)")
            try Data(text.utf8).write(to: url)
            return try FileHandle(forReadingFrom: url)
        }
    }

    private func serve(_ fixture: ServeFixture, _ services: ServeServices) async throws
        -> RunningServe
    {
        let ready = Shared<DaemonListener?>(nil)
        let environment = ServeEnvironment(
            makeServices: { _ in services }, policy: { .debug() }, target: { _ in .anonymous },
            ready: { listener in ready.withLock { $0 = listener } })
        let runner = fixture.runner(environment)
        let arguments = fixture.arguments
        let task = Task { await runner.run(arguments) }
        for _ in 0..<500 {
            if let listener = ready.withLock({ $0 }) {
                return RunningServe(task: task, listener: listener)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        throw AviaryError(.internal, message: "serve did not open its listener")
    }

    /// Services whose `importFiles` copies into `place`'s share for `running` only, and counts
    /// its calls.
    private func services(
        _ fixture: ServeFixture, place: Place, running: RunID?, calls: Shared<Int>
    ) -> ServeServices {
        var services = fixture.services
        let share = place.share
        services.importFiles = {
            (id: RunID, files: [RunFileInbox.File]) async throws(AviaryError) in
            calls.withLock { $0 += 1 }
            guard id == running else {
                throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
            }
            return try await RunFileInbox(share: share, freeBytes: { 100 << 30 })
                .importFilesDetached(files)
        }
        return services
    }

    @Test func filesCrossAndLandInTheInbox() async throws {
        let place = try Place()
        defer { place.remove() }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = FakeRuns.newID()
        let calls = Shared(0)
        let serving = try await serve(
            fixture, services(fixture, place: place, running: run, calls: calls))
        let client = serving.connection()
        let reply = try await client.importFiles(
            ImportFilesRequest(runId: run.rawValue, names: ["a.txt", "../b.txt"]),
            files: [try place.handle("a", "alpha"), try place.handle("b", "beta")])
        #expect(reply.runId == run.rawValue)
        #expect(reply.paths == ["/mnt/share/inbox/1-a.txt", "/mnt/share/inbox/2-b.txt"])
        #expect(
            try String(contentsOf: place.inbox.appendingPathComponent("1-a.txt"), encoding: .utf8)
                == "alpha")
        #expect(
            try String(contentsOf: place.inbox.appendingPathComponent("2-b.txt"), encoding: .utf8)
                == "beta")
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: Negative tests

    @Test func aRunThatDoesNotExistOrIsNotRunningIsRefused() async throws {
        let place = try Place()
        defer { place.remove() }
        let ended = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(ended)])
        defer { fixture.remove() }
        let calls = Shared(0)
        let serving = try await serve(
            fixture, services(fixture, place: place, running: nil, calls: calls))
        let client = serving.connection()
        // Ended: the coordinator no longer holds it, the database does.
        do {
            _ = try await client.importFiles(
                ImportFilesRequest(runId: ended.rawValue, names: ["a"]),
                files: [try place.handle("a")])
            Issue.record("an ended run took files")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("not Running"))
        }
        for text in [FakeRuns.newID().rawValue, "not-an-id", String(repeating: "x", count: 5000)] {
            do {
                _ = try await client.importFiles(
                    ImportFilesRequest(runId: text, names: ["a"]), files: [try place.handle("a")])
                Issue.record("an unknown run took files")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
                #expect(error.message.count < 200)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: place.inbox.path))
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func badRequestsAreRefusedBeforeAnyCopy() async throws {
        let place = try Place()
        defer { place.remove() }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = FakeRuns.newID()
        let calls = Shared(0)
        let serving = try await serve(
            fixture, services(fixture, place: place, running: run, calls: calls))
        let client = serving.connection()
        let id = run.rawValue
        let cases: [(ImportFilesRequest, Int, AviaryError.Code)] = [
            // More names than files, and fewer.
            (ImportFilesRequest(runId: id, names: ["a", "b"]), 1, .invalidState),
            (ImportFilesRequest(runId: id, names: ["a"]), 2, .invalidState),
            // More than 20 files.
            (ImportFilesRequest(runId: id, names: (0..<21).map { "f\($0)" }), 21, .capacity),
            // More than 20 handles is refused first, whatever the request holds.
            (ImportFilesRequest(runId: id, names: ["a"]), 21, .capacity),
            // A request over 64 KiB: 20 names of 4000 bytes each.
            (
                ImportFilesRequest(
                    runId: id, names: (0..<20).map { _ in String(repeating: "m", count: 4000) }),
                20, .invalidState
            ),
            // A given name over its byte limit.
            (
                ImportFilesRequest(runId: id, names: [String(repeating: "n", count: 4097)]), 1,
                .invalidState
            ),
        ]
        for (request, count, code) in cases {
            let handles = try (0..<count).map { try place.handle("h\($0)") }
            do {
                _ = try await client.importFiles(request, files: handles)
                Issue.record(
                    "a bad request was taken: \(request.names.count) names, \(count) files")
            } catch let error as AviaryError {
                #expect(error.code == code, "\(error.message)")
            }
        }
        #expect(calls.withLock { $0 } == 0)
        #expect(!FileManager.default.fileExists(atPath: place.inbox.path))
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aFolderOrADeviceHandedOverXPCIsRefused() async throws {
        let place = try Place()
        defer { place.remove() }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = FakeRuns.newID()
        let calls = Shared(0)
        let serving = try await serve(
            fixture, services(fixture, place: place, running: run, calls: calls))
        let client = serving.connection()
        let folder = FileHandle(
            fileDescriptor: open(place.root.path, O_RDONLY | O_DIRECTORY), closeOnDealloc: true)
        let device = try #require(FileHandle(forReadingAtPath: "/dev/zero"))
        for handle in [folder, device] {
            do {
                _ = try await client.importFiles(
                    ImportFilesRequest(runId: run.rawValue, names: ["x"]), files: [handle])
                Issue.record("a file that is not regular was taken")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
            }
        }
        #expect(
            (try? FileManager.default.contentsOfDirectory(atPath: place.inbox.path)) ?? [] == [])
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func theDefaultServiceRefuses() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let place = try Place()
        defer { place.remove() }
        let serving = try await serve(fixture, fixture.services)
        let client = serving.connection()
        await #expect(throws: AviaryError.self) {
            _ = try await client.importFiles(
                ImportFilesRequest(runId: FakeRuns.newID().rawValue, names: ["a"]),
                files: [try place.handle("a")])
        }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }
}
