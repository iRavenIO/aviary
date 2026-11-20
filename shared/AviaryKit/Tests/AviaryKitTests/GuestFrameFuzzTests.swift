import Foundation
import Testing

@testable import AviaryKit

/// Fuzz level of spec 17.1 for the vsock wire format (plan task 2, spec S-2 at unit level):
/// every fixture, mutated from a seed and delivered in random pieces, must give a value or an
/// `AviaryError`, never a crash or a hang. A value must encode again and read back the same, and
/// how the bytes are cut into pieces must not change the outcome.
///
/// `AVIARY_PROPERTY_ITERATIONS` sets the number of mutated inputs (default 500) and
/// `AVIARY_PROPERTY_SEED` the first seed (decimal or `0x` hex). A failure names its seed.
@Suite struct GuestFrameFuzzTests {
    static let defaultSeed: UInt64 = 0x5EED_0014_0003
    static let shardCount = 8
    static let shards = Array(0..<shardCount)

    static var iterations: Int {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_ITERATIONS"],
            let n = Int(text), n > 0
        else { return 500 }
        return n
    }

    static var baseSeed: UInt64 {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_SEED"] else {
            return defaultSeed
        }
        if text.hasPrefix("0x") { return UInt64(text.dropFirst(2), radix: 16) ?? defaultSeed }
        return UInt64(text) ?? defaultSeed
    }

    /// The framed bytes of every fixture, and every JSON payload framed again, so mutations
    /// reach both the frame layer and the message layer.
    static let corpus: [[UInt8]] = {
        var inputs: [[UInt8]] = []
        var seen = Set<String>()
        for testCase in GuestFixtures.cases where seen.insert(testCase.file).inserted {
            if let bytes = try? GuestFixtures.hex(testCase.file) {
                inputs.append(bytes)
            }
            if let json = try? GuestFixtures.json(testCase.file) {
                inputs.append(json)
            }
        }
        return inputs
    }()

    /// Bytes that matter to frames, JSON, UTF-8 and base64.
    static let interesting: [UInt8] =
        Array(" \t\n\r\"\\/:,[]{}-+.0123456789eEtfnu=aAzZ_".utf8)
        + [0x00, 0x01, 0x02, 0x05, 0x10, 0x7F, 0x80, 0xBF, 0xC0, 0xED, 0xEF, 0xF0, 0xFF]

    static let snippets: [String] = [
        #""type":"#, #""hello""#, #""stepOutput""#, #""sequence":"#, #"\u0000"#, #"\ud800"#,
        "9007199254740992", "-1", "1e9", "[[[[[[[[[", "}}}}", #""x":null,"#, "true", "\u{FEFF}",
    ]

    static func mutate(_ input: [UInt8], _ rng: inout FuzzGenerator) -> [UInt8] {
        var bytes = input
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            let position = bytes.isEmpty ? 0 : Int.random(in: 0..<bytes.count, using: &rng)
            switch Int.random(in: 0..<8, using: &rng) {
            case 0 where !bytes.isEmpty:
                bytes[position] = rng.pick(interesting)
            case 1:
                bytes.insert(rng.pick(interesting), at: position)
            case 2 where !bytes.isEmpty:
                let end = min(bytes.count, position + Int.random(in: 1...16, using: &rng))
                bytes.removeSubrange(position..<end)
            case 3 where !bytes.isEmpty:
                let end = min(bytes.count, position + Int.random(in: 1...64, using: &rng))
                bytes.insert(contentsOf: bytes[position..<end], at: position)
            case 4 where !bytes.isEmpty:
                bytes[position] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
            case 5:
                bytes.insert(contentsOf: Array(rng.pick(snippets).utf8), at: position)
            case 6 where bytes.count >= 4:
                // Rewrite the length field, the most sensitive part of a frame.
                let length = UInt32.random(in: 0...UInt32(Frame.maxPayloadLength + 2), using: &rng)
                bytes[0] = UInt8(truncatingIfNeeded: length >> 24)
                bytes[1] = UInt8(truncatingIfNeeded: length >> 16)
                bytes[2] = UInt8(truncatingIfNeeded: length >> 8)
                bytes[3] = UInt8(truncatingIfNeeded: length)
            default:
                bytes = Array(bytes.prefix(position))
            }
        }
        return bytes
    }

    /// The frames of `bytes` delivered in random pieces, or the error that ended the stream.
    static func chunkedFrames(
        _ bytes: [UInt8],
        _ rng: inout FuzzGenerator
    ) -> Result<[Frame], AviaryError> {
        var decoder = FrameDecoder()
        var frames: [Frame] = []
        var offset = 0
        do {
            while offset < bytes.count {
                let size = Int.random(in: 1...max(1, min(97, bytes.count - offset)), using: &rng)
                var input = bytes[offset..<offset + size]
                offset += size
                while let frame = try decoder.next(from: &input) {
                    frames.append(frame)
                }
                if !input.isEmpty { return .failure(AviaryError(.internal, message: "left input")) }
            }
            try decoder.finish()
            return .success(frames)
        } catch {
            return .failure(error)
        }
    }

    /// What is wrong with the outcome for `bytes`, or `nil`.
    static func problem(_ bytes: [UInt8], _ rng: inout FuzzGenerator) -> String? {
        let whole: Result<[Frame], AviaryError>
        do {
            whole = .success(try FrameDecoder.decodeAll(bytes))
        } catch {
            whole = .failure(error)
        }
        let pieces = chunkedFrames(bytes, &rng)
        switch (whole, pieces) {
        case (.success(let a), .success(let b)) where a != b:
            return "pieces gave other frames than the whole buffer"
        case (.success, .failure(let error)):
            return "pieces failed where the whole buffer did not: \(error.message)"
        case (.failure, .success):
            return "pieces succeeded where the whole buffer failed"
        default:
            break
        }
        var payloads: [[UInt8]] = [bytes]
        if case .success(let frames) = whole {
            payloads += frames.map(\.payload)
        }
        for payload in payloads {
            if let problem = roundTrip(GuestControlMessage.self, payload) { return problem }
            if let problem = roundTrip(HostControlMessage.self, payload) { return problem }
            if let problem = roundTrip(GuestEventMessage.self, payload) { return problem }
            if let problem = roundTrip(EventAcknowledgement.self, payload) { return problem }
        }
        return nil
    }

    /// A decoded value must encode and decode back to itself.
    static func roundTrip<M: GuestWireMessage>(_ type: M.Type, _ payload: [UInt8]) -> String? {
        let value: M
        do {
            value = try M.decode(payload: payload)
        } catch {
            return error.message.isEmpty ? "\(M.self): an error without a message" : nil
        }
        do {
            let again = try M.decode(frame: try value.frame())
            return again == value ? nil : "\(M.self): the value changed in a round trip"
        } catch {
            return "\(M.self): a decoded value did not encode: \(error.message)"
        }
    }

    @Test func corpusIsFound() {
        #expect(Self.corpus.count >= 150)
    }

    @Test(arguments: shards) func mutatedFixtures(shard: Int) {
        guard !Self.corpus.isEmpty else { return }
        for i in stride(from: shard, to: Self.iterations, by: Self.shardCount) {
            let seed = Self.baseSeed &+ UInt64(i)
            var rng = FuzzGenerator(seed: seed)
            let bytes = Self.mutate(rng.pick(Self.corpus), &rng)
            let start = Date()
            if let problem = Self.problem(bytes, &rng) {
                Issue.record(
                    """
                    seed \(seed): \(problem); rerun with AVIARY_PROPERTY_SEED=\(seed) \
                    AVIARY_PROPERTY_ITERATIONS=1
                    input: \(bytes.map { String(format: "%02x", $0) }.joined())
                    """)
                return
            }
            let seconds = Date().timeIntervalSince(start)
            if seconds > 2 {
                Issue.record("seed \(seed): took \(seconds) s")
                return
            }
        }
    }

    @Test func randomBytes() {
        var rng = FuzzGenerator(seed: Self.baseSeed ^ 0xFFFF)
        for _ in 0..<max(50, Self.iterations / 10) {
            let count = Int.random(in: 0...64, using: &rng)
            let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
            if let problem = Self.problem(bytes, &rng) {
                Issue.record("random bytes \(bytes): \(problem)")
                return
            }
        }
    }
}

/// SplitMix64, so a failing input can be made again from its seed.
struct FuzzGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[Int.random(in: 0..<items.count, using: &self)]
    }
}
