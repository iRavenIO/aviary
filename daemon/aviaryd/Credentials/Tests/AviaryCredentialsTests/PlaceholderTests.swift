import AviaryKit
import Foundation
import Testing

@testable import AviaryCredentials

@Suite struct PlaceholderTests {
    /// Returns the queued byte arrays in order, then the last one forever.
    private final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[UInt8]]
        init(_ items: [[UInt8]]) { self.items = items }
        func next(_ count: Int) throws -> [UInt8] {
            lock.withLock { items.count > 1 ? items.removeFirst() : items[0] }
        }
    }

    @Test func mintsPrefixSlotAndRandomHex() throws {
        let minter = PlaceholderMinter()
        let slot = try SlotName("anthropic")
        let value = try minter.mint(run: "r_1", slot: slot)
        #expect(value.hasPrefix("avx_ph_anthropic_"))
        #expect(value.count == Placeholder.length(prefix: Placeholder.defaultPrefix, slot: slot))
        let hex = value.dropFirst("avx_ph_anthropic_".count)
        #expect(hex.count == Placeholder.randomHexDigits)
        #expect(hex.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(minter.placeholders(run: "r_1") == [slot: value])
    }

    @Test func usesTheSlotPrefix() throws {
        let value = try PlaceholderMinter().mint(
            run: "r_1", slot: SlotName("anthropic"), prefix: "sk-ant-")
        #expect(value.hasPrefix("sk-ant-anthropic_"))
    }

    @Test func isUniquePerRunAndSlot() throws {
        let minter = PlaceholderMinter()
        let a = try SlotName("a")
        let b = try SlotName("b")
        var seen = Set<String>()
        for run in ["r_1", "r_2", "r_3"] {
            seen.insert(try minter.mint(run: run, slot: a))
            seen.insert(try minter.mint(run: run, slot: b))
        }
        #expect(seen.count == 6)
        #expect(throws: AviaryError.self) { try minter.mint(run: "r_1", slot: a) }
    }

    @Test func drawsAgainOnACollision() throws {
        let queue = Queue([
            [1, 1, 1, 1, 1, 1, 1, 1], [1, 1, 1, 1, 1, 1, 1, 1], [2, 2, 2, 2, 2, 2, 2, 2],
        ])
        let minter = PlaceholderMinter(random: queue.next)
        let slot = try SlotName("a")
        let first = try minter.mint(run: "r_1", slot: slot)
        let second = try minter.mint(run: "r_2", slot: slot)
        #expect(first == "avx_ph_a_0101010101010101")
        #expect(second == "avx_ph_a_0202020202020202")
    }

    @Test func givesUpWhenTheGeneratorRepeats() throws {
        let minter = PlaceholderMinter(random: { _ in [7, 7, 7, 7, 7, 7, 7, 7] })
        let slot = try SlotName("a")
        _ = try minter.mint(run: "r_1", slot: slot)
        #expect(throws: AviaryError.self) { try minter.mint(run: "r_2", slot: slot) }
        let short = PlaceholderMinter(random: { _ in [1] })
        #expect(throws: AviaryError.self) { try short.mint(run: "r_1", slot: slot) }
    }

    @Test(arguments: ["", "a b", "a.b", "é", "a\n", String(repeating: "a", count: 33)])
    func refusesBadPrefixes(prefix: String) throws {
        let slot = try SlotName("a")
        #expect(throws: AviaryError.self) {
            try PlaceholderMinter().mint(run: "r_1", slot: slot, prefix: prefix)
        }
    }

    @Test(arguments: ["", "r 1", "r\n", String(repeating: "r", count: 129)])
    func refusesBadRunIDs(run: String) throws {
        let slot = try SlotName("a")
        #expect(throws: AviaryError.self) { try PlaceholderMinter().mint(run: run, slot: slot) }
    }

    @Test func findsAPlaceholderOfTheRunOnly() throws {
        let minter = PlaceholderMinter()
        let mine = try minter.mint(run: "r_1", slot: SlotName("a"))
        let theirs = try minter.mint(run: "r_2", slot: SlotName("a"))
        #expect(minter.holdsPlaceholder(of: "r_1", in: "x-api-key: \(mine)"))
        #expect(minter.holdsPlaceholder(of: "r_1", in: "Bearer \(mine)tail"))
        #expect(!minter.holdsPlaceholder(of: "r_1", in: "Bearer \(theirs)"))
        #expect(!minter.holdsPlaceholder(of: "r_1", in: String(mine.dropLast())))
        #expect(!minter.holdsPlaceholder(of: "r_1", in: ""))
        #expect(!minter.holdsPlaceholder(of: "r_9", in: mine))
        minter.release(run: "r_1")
        #expect(!minter.holdsPlaceholder(of: "r_1", in: mine))
        #expect(minter.holdsPlaceholder(of: "r_2", in: theirs))
    }

    @Test func containsMatchesBytes() {
        #expect(Placeholder.contains("abc", anyOf: ["bc"]))
        #expect(!Placeholder.contains("ab", anyOf: ["abc", ""]))
        #expect(!Placeholder.contains("abc", anyOf: [String]()))
    }
}
