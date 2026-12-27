import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import Synchronization
import Testing

@testable import aviaryd

/// The runs whose end the store did not take.
@Suite struct EndedRunReaderTests {
    private struct Rows: RunReading {
        var runs: [Run]
        func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run] {
            let found = runs.filter { filter.states?.contains($0.state) ?? true }
                .sorted { $0.id > $1.id }
            return Array(found.dropFirst(filter.offset).prefix(filter.limit))
        }
        func get(_ id: RunID) async throws(AviaryError) -> Run? { runs.first { $0.id == id } }
    }

    @Test func aRunThatIsOverNeverReadsAsRunning() async throws {
        let generator = ULIDGenerator()
        let runs = [RunState.completed, .running, .running, .completed].map {
            FakeReader.run(RunID(generator: generator), state: $0)
        }
        let over = runs[1].id
        let end = UnwrittenRunEnd(
            state: .failed, endedAt: 9, exitCode: 3, failureReason: "no room", task: nil)
        let reader = EndedRunReader(stored: Rows(runs: runs), ends: { [over: end] })

        let row = try #require(try await reader.get(over))
        #expect(row.state == .failed && row.endedAt == 9 && row.exitCode == 3)
        #expect(try HeadlessResult.reply(for: row).failureReason == "no room")
        #expect(try await reader.get(runs[2].id)?.state == .running)
        #expect(
            try await reader.list(RunListRequest()).map(\.state)
                == [.completed, .running, .failed, .completed])
        #expect(
            try await reader.list(RunListRequest(states: [.running])).map(\.id) == [runs[2].id])
        let ended = RunListRequest(states: [.completed, .failed], limit: 2)
        #expect(try await reader.list(ended).map(\.id) == [runs[3].id, over])
        var next = ended
        next.offset = 2
        #expect(try await reader.list(next).map(\.id) == [runs[0].id])
        // Without such an end the rows are the store's.
        let plain = EndedRunReader(stored: Rows(runs: runs), ends: { [:] })
        #expect(try await plain.list(RunListRequest(states: [.running])).count == 2)
    }
}
