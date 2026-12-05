import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 22 (rulings S6, S7, S9 of the context plan): the types of `contextFiles` and
/// `readContextFile`.
final class XPCContextFilesTests: XCTestCase {
    static let listing = ContextEntryListing(
        id: "rules", title: "Rules", base: .workspace, folder: true, status: .ok,
        files: [ContextFileItem(name: "a.md", size: 12), ContextFileItem(name: "b/c.md", size: 0)])
    static let file = ContextFileReply(text: "line\n\u{FFFD}", size: 300_000, truncated: true)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(T.self, from: data), value)
    }

    func testTheTypesRoundTrip() throws {
        try roundTrip(ContextFilesRequest(runId: "run_1"))
        try roundTrip(ContextFileRequest(runId: "run_1", entry: "rules", index: 63))
        try roundTrip(ContextFilesReply(entries: [Self.listing]))
        for status in ContextEntryStatus.allCases {
            try roundTrip(
                ContextEntryListing(
                    id: "memory", title: "Memory", base: .home, folder: false, status: status,
                    files: []))
        }
        try roundTrip(Self.file)
        try roundTrip(ContextFileReply(text: "", size: 0, truncated: false))
    }

    func testAnUnknownStatusOrBaseDoesNotDecode() {
        let base = #"{"id":"a","title":"A","base":"root","folder":false,"status":"ok","files":[]}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(ContextEntryListing.self, from: Data(base.utf8)))
        let status = #"{"id":"a","title":"A","base":"home","folder":false,"status":"x","files":[]}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(ContextEntryListing.self, from: Data(status.utf8)))
    }

    func testBothCallsRoundTripOverXPC() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let files = try await connection.contextFiles(ContextFilesRequest(runId: "run_1"))
        XCTAssertEqual(files, ContextFilesReply(entries: [Self.listing]))
        let file = try await connection.readContextFile(
            ContextFileRequest(runId: "run_1", entry: "rules", index: 0))
        XCTAssertEqual(file, Self.file)
    }
}
