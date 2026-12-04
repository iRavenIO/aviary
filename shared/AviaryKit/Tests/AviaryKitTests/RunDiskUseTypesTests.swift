import Foundation
import XCTest

@testable import AviaryKit

// Ruling E93: protocol 10 carries a run's measured size and the time of its clean-up, and
// `runDiskUse` measures a run on demand.

extension FakeDaemon {
    func runDiskUse(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let result: Result<RunDiskUseReply, AviaryError> =
            runId == "unknown"
            ? .failure(AviaryError(.notFound, message: "The run does not exist."))
            : .success(
                RunDiskUseReply(
                    runId: runId, diskBytes: 12, diskApparentBytes: 4400, measuredAt: 9))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }
}

final class RunDiskUseTypesTests: XCTestCase {
    private func summary() -> RunSummary {
        RunSummary(
            id: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default")
    }

    func testTheProtocolIsEleven() {
        XCTAssertEqual(ProtocolVersion.current, 15)
    }

    func testASummaryWithTheNewFieldsRoundTrips() throws {
        var full = summary()
        full.diskBytes = 12
        full.diskApparentBytes = 4400
        full.diskMeasuredAt = 7
        full.cleanedAt = 8
        let data = try JSONEncoder().encode(full)
        let back = try JSONDecoder().decode(RunSummary.self, from: data)
        XCTAssertEqual(back, full)
        XCTAssertEqual(back.diskBytes, 12)
        XCTAssertEqual(back.diskApparentBytes, 4400)
        XCTAssertEqual(back.diskMeasuredAt, 7)
        XCTAssertEqual(back.cleanedAt, 8)
    }

    func testASummaryWithoutTheNewFieldsDecodes() throws {
        let old = Data(
            #"{"id":"run_01ARZ3NDEKTSV4RRFFQ69G5FAV","projectId":"p-abc123","agentId":"claude-code","state":"completed","cwd":"/work/p","profile":"default"}"#
                .utf8)
        let back = try JSONDecoder().decode(RunSummary.self, from: old)
        XCTAssertEqual(back, summary())
        XCTAssertNil(back.diskBytes)
        XCTAssertNil(back.diskApparentBytes)
        XCTAssertNil(back.diskMeasuredAt)
        XCTAssertNil(back.cleanedAt)
        // An empty summary leaves the keys out.
        let text = String(decoding: try JSONEncoder().encode(summary()), as: UTF8.self)
        XCTAssertFalse(text.contains("disk"))
        XCTAssertFalse(text.contains("cleanedAt"))
    }

    func testARunWithoutTheNewFieldsDecodes() throws {
        let run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p", agentId: "a", state: .completed,
            cwd: "/w", profile: "default", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist)
        var object =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(run)) as? [String: Any]
            ?? [:]
        object["diskBytes"] = nil
        let back = try JSONDecoder().decode(
            Run.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(back, run)
        XCTAssertNil(back.cleanedAt)
    }

    func testRunDiskUseTravelsAndAnUnknownRunIsRefused() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.runDiskUse("run_01ARZ3NDEKTSV4RRFFQ69G5FAV")
        XCTAssertEqual(
            reply,
            RunDiskUseReply(
                runId: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", diskBytes: 12, diskApparentBytes: 4400,
                measuredAt: 9))
        do {
            _ = try await connection.runDiskUse("unknown")
            XCTFail("an unknown run must be refused")
        } catch let error as AviaryError {
            XCTAssertEqual(error.code, .notFound)
        }
    }
}
