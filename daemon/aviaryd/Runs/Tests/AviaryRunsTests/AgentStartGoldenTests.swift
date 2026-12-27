import Foundation
import Testing

@testable import AviaryRuns

/// The files and arguments of an agent's start stay what they were.
@Suite struct AgentStartGoldenTests {
    /// `make vectors-write` sets it: the set is written in place of being compared.
    static var writes: Bool { ProcessInfo.processInfo.environment["AVIARY_WRITE_VECTORS"] == "1" }
    /// Where a run that finds a difference puts what the code writes now.
    static let scratch = AgentStartGolden.root.appendingPathComponent(".build/agent-start")

    @Test func theCodeStillWritesTheVectors() async throws {
        let manager = FileManager.default
        let made = try await AgentStartGolden.generate()
        let folder = AgentStartGolden.folder
        let there = try manager.subpathsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") || $0.hasSuffix(".txt") }
        let target = Self.writes ? folder : Self.scratch
        if !Self.writes { try? manager.removeItem(at: target) }
        var different: [String] = []
        for (path, data) in made.sorted(by: { $0.key < $1.key }) {
            guard (try? Data(contentsOf: folder.appendingPathComponent(path))) != data else {
                continue
            }
            different.append(path)
            let place = target.appendingPathComponent(path)
            try manager.createDirectory(
                at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: place)
        }
        let gone = there.filter { made[$0] == nil }
        if Self.writes {
            for path in gone { try manager.removeItem(at: folder.appendingPathComponent(path)) }
            return
        }
        #expect(
            different.isEmpty && gone.isEmpty,
            "not what the code writes: \(different + gone); see \(target.path)")
    }

    /// Security: no secret of this Mac is in what the VM gets. The set is what the VM gets.
    @Test func theSetHoldsNoSecret() throws {
        let folder = AgentStartGolden.folder
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        #expect(paths.count > 10)
        for path in paths where path.hasSuffix(".json") || path.hasSuffix(".txt") {
            let text = try String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8)
            for secret in [
                "a-secret-no-vm-may-see", RunHostFileTests.refresh, RunHostFileTests.jwt(),
                NSHomeDirectory(), NSTemporaryDirectory(),
            ] { #expect(!text.contains(secret), "\(path)") }
        }
    }
}
