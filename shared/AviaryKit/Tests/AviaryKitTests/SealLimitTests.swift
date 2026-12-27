import Foundation
import Testing

@testable import AviaryKit

// A seal in an export file is written by a stranger, who can sign it with keys of his own. Each valid
// signature hashes the whole seal again, so a long seal with many signatures cost the square of its
// size.

extension SealTests {
    /// A seal with a device id of `text` bytes that repeats one valid P-384 signature `count` times.
    private func hostile(text: Int, count: Int, more: [String: JSONValue] = [:]) throws -> Data {
        let made = try Seal.make(
            SealBody(
                deviceId: String(repeating: "d", count: text), scope: .run, runId: "run-1",
                head: head, seq: 7, ts: 1), signers: [mlDsa, p384])
        var members = try object(made)
        guard case .array(let signatures)? = members["signatures"] else {
            throw SealError.malformed("test")
        }
        members["signatures"] = .array(
            [signatures[0]] + Array(repeating: signatures[1], count: count))
        return try encode(members.merging(more) { $1 })
    }

    /// The bytes that the signatures of `seal` hash, and whether it passes.
    private func work(_ seal: Data) -> (hashed: Int, passes: Bool) {
        var hashed = 0
        let body = try? Seal.verify(seal, policy: .hybrid, keys: keys) { key, signature, message in
            hashed += message.count
            return key.isValid(signature, for: message)
        }
        return (hashed, body != nil)
    }

    // Security negative: twice the seal is not four times the work.
    @Test func theWorkForASealHasALimit() throws {
        for size in [1, 2] {
            let seal = try hostile(text: size * 70_000, count: size * 40)
            #expect(work(seal) == (0, false))
        }
        // The most that a seal inside both limits can cost.
        let most = work(try hostile(text: 50_000, count: 15))
        #expect(most.passes)
        #expect(most.hashed <= Seal.maxSignatures * Seal.maxBytes)
    }

    @Test func sixteenSignaturesPassAndSeventeenDoNot() throws {
        #expect(work(try hostile(text: 10, count: 15)).passes)
        #expect(work(try hostile(text: 10, count: 16)) == (0, false))
    }

    @Test func theSizeIsHeldToTheByte() throws {
        #expect(work(try sized(Seal.maxBytes)).passes)
        #expect(work(try sized(Seal.maxBytes + 1)) == (0, false))
    }

    /// A seal of exactly `size` bytes. The length of a P-384 signature changes by some bytes from one
    /// to the next, so it is made again until it fits.
    private func sized(_ size: Int) throws -> Data {
        let rest = try hostile(text: 0, count: 1).count
        for _ in 0..<1_000 {
            let seal = try hostile(text: size - rest, count: 1)
            if seal.count == size { return seal }
        }
        throw SealError.malformed("test")
    }

    /// The members come before the signatures: a wrong one costs no signature.
    @Test func aWrongMemberCostsNoSignature() throws {
        for more: [String: JSONValue] in [
            ["note": "x"], ["schema": "aviary-seal/v2"], ["seq": -1], ["scope": "install"],
            ["policy": "none"], ["head": 1],
        ] {
            #expect(work(try hostile(text: 10, count: 1, more: more)) == (0, false))
        }
    }
}
