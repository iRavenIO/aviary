import Foundation
import Testing

@testable import AviaryKit

@Suite("ULIDTests")
struct ULIDTests {
    private static let crockford = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    private func generator(time: @escaping @Sendable () -> UInt64) -> ULIDGenerator {
        ULIDGenerator(clock: time, random: { count in [UInt8](repeating: 0, count: count) })
    }

    @Test func hasTwentySixCrockfordCharacters() {
        let id = ULIDGenerator().next()
        #expect(id.string.count == 26)
        #expect(Set(id.string).isSubset(of: Self.crockford))
    }

    @Test func monotonicWithinOneMillisecond() {
        // Fixed clock and constant random bytes: only the counter can keep ids ordered.
        let gen = generator(time: { 1_700_000_000_000 })
        let ids = (0..<1000).map { _ in gen.next() }
        for (a, b) in zip(ids, ids.dropFirst()) {
            #expect(a < b)
            #expect(a.string < b.string)
        }
        #expect(Set(ids).count == 1000)
    }

    @Test func monotonicWithRandomBytesGoingDown() {
        let counter = Mutex8()
        let gen = ULIDGenerator(
            clock: { 42 },
            random: { count in [UInt8](repeating: UInt8(255 - counter.next()), count: count) })
        let ids = (0..<200).map { _ in gen.next() }
        #expect(ids == ids.sorted())
    }

    @Test func sortableByTime() {
        let times = [1_000, 2_000, 3_000, 10_000_000_000_000] as [UInt64]
        let ids = times.map { ULID(timeMilliseconds: $0, random: [UInt8](repeating: 7, count: 10)) }
        #expect(ids.map(\.string) == ids.map(\.string).sorted())
        #expect(ids.map(\.timeMilliseconds) == times)
    }

    @Test func stringRoundTrip() throws {
        let id = ULIDGenerator().next()
        #expect(ULID(string: id.string) == id)
        #expect(ULID(string: "short") == nil)
        #expect(ULID(string: String(repeating: "U", count: 26)) == nil)
        #expect(ULID(string: "80000000000000000000000000") == nil)
    }

    @Test func knownValue() {
        let id = ULID(timeMilliseconds: 0, random: [])
        #expect(id.string == String(repeating: "0", count: 26))
        #expect(ULID(timeMilliseconds: 1, random: []).string == "00000000010000000000000000")
    }

    @Test func prefixedIDs() throws {
        let gen = generator(time: { 5 })
        let run = RunID(generator: gen)
        let img = ImageID(generator: gen)
        let base = BaseImageID(generator: gen)
        #expect(run.rawValue.hasPrefix("run_") && run.rawValue.count == 30)
        #expect(img.rawValue.hasPrefix("img_"))
        #expect(base.rawValue.hasPrefix("base_") && base.rawValue.count == 31)
        #expect(RunID(rawValue: img.rawValue) == nil)
        #expect(RunID(rawValue: run.rawValue) == run)
        let data = try JSONEncoder().encode([run])
        #expect(String(decoding: data, as: UTF8.self) == "[\"\(run.rawValue)\"]")
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([RunID].self, from: Data("[\"run_bad\"]".utf8))
        }
    }
}

private final class Mutex8: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
