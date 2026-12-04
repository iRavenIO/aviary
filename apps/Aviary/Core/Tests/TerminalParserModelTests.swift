import Foundation
import Testing

@testable import AviaryAppCore

/// The states of SwiftTerm 1.11.2's parser (`EscapeSequenceParser.swift`, its transition table
/// and its ground shortcut), only as far as they decide where a byte goes. The app's package
/// does not link SwiftTerm, so its table is written out here.
struct TerminalParserModel {
    enum State: Equatable {
        case ground, escape, escapeIntermediate
        case csiEntry, csiParam, csiIntermediate, csiIgnore
        case osc, apc, sosPm, dcs
    }

    private(set) var state = State.ground
    /// The final bytes of the CSI sequences dispatched.
    private(set) var csiFinals: [UInt8] = []

    /// True once a control string began: an OSC, APC, SOS, PM or DCS.
    var inString: Bool { [.osc, .apc, .sosPm, .dcs].contains(state) }

    private static func isExecutable(_ c: UInt8) -> Bool { c <= 0x18 || (0x1C...0x1F).contains(c) }

    mutating func feed(_ bytes: [UInt8]) -> Bool {
        for byte in bytes {
            step(byte)
            if inString { return false }
        }
        return true
    }

    private mutating func step(_ byte: UInt8) {
        if state == .ground && byte > 0x1F { return }
        let c = min(byte, 0xA0)
        let exec = Self.isExecutable(c)
        switch state {
        case .ground:
            if exec { return }
        case .escape:
            if exec || c == 0x7F { return }
            switch c {
            case 0x5D:
                state = .osc
                return
            case 0x5F:
                state = .apc
                return
            case 0x58, 0x5E:
                state = .sosPm
                return
            case 0x50:
                state = .dcs
                return
            case 0x5B:
                state = .csiEntry
                return
            case 0x20...0x2F:
                state = .escapeIntermediate
                return
            case 0x30...0x7E:
                state = .ground
                return
            default: break
            }
        case .escapeIntermediate:
            if exec || c == 0x7F || (0x20...0x2F).contains(c) { return }
            if (0x30...0x7E).contains(c) {
                state = .ground
                return
            }
        case .csiEntry:
            if exec || c == 0x7F { return }
            switch c {
            case 0x40...0x7E:
                dispatch(c)
                return
            case 0x30...0x39, 0x3B, 0x3C...0x3F:
                state = .csiParam
                return
            case 0x20...0x2F:
                state = .csiIntermediate
                return
            default: break
            }
        case .csiParam:
            if exec || c == 0x7F { return }
            switch c {
            case 0x30...0x3B: return
            case 0x40...0x7E:
                dispatch(c)
                return
            case 0x3C...0x3F:
                state = .csiIgnore
                return
            case 0x20...0x2F:
                state = .csiIntermediate
                return
            default: break
            }
        case .csiIntermediate:
            if exec || c == 0x7F || (0x20...0x2F).contains(c) { return }
            switch c {
            case 0x30...0x3F:
                state = .csiIgnore
                return
            case 0x40...0x7E:
                dispatch(c)
                return
            default: break
            }
        case .csiIgnore:
            if exec || c == 0x7F || (0x20...0x3F).contains(c) || c == 0xA0 { return }
            if (0x40...0x7E).contains(c) {
                state = .ground
                return
            }
        case .osc, .apc, .sosPm, .dcs:
            return
        }
        // The rules for any state, then the default: an error that goes to ground.
        switch c {
        case 0x1B: state = .escape
        case 0x9D: state = .osc
        case 0x9F: state = .apc
        case 0x98, 0x9E: state = .sosPm
        case 0x90: state = .dcs
        case 0x9B: state = .csiEntry
        default: state = .ground
        }
    }

    private mutating func dispatch(_ final: UInt8) {
        csiFinals.append(final)
        state = .ground
    }
}

/// Finding M1 of the wave 12 review: the guard must never be out of step with SwiftTerm's
/// parser, so no OSC or other control string, and no `CSI ... t`, ever reaches SwiftTerm.
@Suite struct TerminalParserAgreementTests {
    /// Passes `chunks` through a guard and the parser model. Fails when SwiftTerm would start a
    /// control string or run a window report.
    private func check(_ chunks: [[UInt8]]) -> (out: [UInt8], safe: Bool, clipboard: String?) {
        var g = TerminalOutputGuard()
        var model = TerminalParserModel()
        var out: [UInt8] = []
        var safe = true
        for chunk in chunks {
            let passed = g.filter(chunk)
            out += passed
            if !model.feed(passed) { safe = false }
        }
        if model.csiFinals.contains(0x74) { safe = false }
        return (out, safe, g.takeClipboardText())
    }

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
    private let set52 = Array("52;c;\(Data("pwned".utf8).base64EncodedString())".utf8)

    @Test func escapeFollowedByAnEightBitOSCNeverReachesSwiftTerm() {
        let r = check([[0x1B, 0x9D] + set52 + [0x07] + bytes("ok")])
        #expect(r.safe)
        #expect(r.clipboard == nil)
        #expect(r.out == bytes("ok"))
    }

    @Test func anEightBitOSCInsideACSINeverReachesSwiftTerm() {
        let r = check([bytes("\u{1B}[1") + [0x9D] + set52 + [0x07] + bytes("ok")])
        #expect(r.safe)
        #expect(r.clipboard == nil)
        #expect(r.out == bytes("ok"))
    }

    @Test func rawC1BytesAndTheirUTF8FormsInGroundStayText() {
        for prefix: [UInt8] in [[0x9D], [0x9C], [0xC2, 0x9D], [0xC2, 0x9C]] {
            let input = prefix + set52 + [0x07] + bytes("ok")
            let r = check([input])
            #expect(r.safe)
            #expect(r.clipboard == nil)
            #expect(r.out == input)  // SwiftTerm shows them as text in ground.
        }
    }

    @Test func controlsAfterAnEscapeDoNotPutTheGuardOutOfStep() {
        // The review's case: SwiftTerm runs the line feed and stays in escape, so a later `]`
        // would start an OSC. Then CAN inside an escape and a CSI, and ESC ESC.
        let cases: [[UInt8]] = [
            bytes("\u{1B}\n]") + set52 + [0x07],
            bytes("\u{1B}\u{18}]") + set52 + [0x07],
            bytes("\u{1B}[14\u{18}t"),
            bytes("\u{1B}\u{1B}\u{1B}]0;x\u{07}]") + set52 + [0x07],
            bytes("\u{1B}(\n]") + set52 + [0x07],
            bytes("\u{1B}[1;2\u{7F}t"),
        ]
        for input in cases {
            let r = check([input])
            // An OSC 52 that SwiftTerm too would read as one may be handed on to the gate.
            #expect(r.safe, "\(input)")
        }
    }

    @Test func anEscapeInsideThePayloadEndsItWithoutASet() {
        let r = check([bytes("\u{1B}]52;c;cHd") + [0x1B] + bytes("]0;t\u{07}ok")])
        #expect(r.safe)
        #expect(r.clipboard == nil)
        #expect(r.out == bytes("ok"))
    }

    @Test func aTooLongCSIIsDroppedUpToItsFinalByte() {
        let long = bytes("\u{1B}[") + Array(repeating: 0x31, count: 100) + bytes("t]")
        let r = check([long + set52 + [0x07] + bytes("ok")])
        #expect(r.safe)
        #expect(!r.out.contains(0x1B))
    }

    @Test func persianTextWithContinuationBytesInTheC1RangeStillShows() {
        let text = "\u{1B}[1mسلام دنیا\u{1B}[0m Ω ✓ 日本"
        let r = check([bytes(text)])
        #expect(r.safe)
        #expect(String(decoding: r.out, as: UTF8.self) == text)
        // The same split into single bytes.
        let split = check(bytes(text).map { [$0] })
        #expect(String(decoding: split.out, as: UTF8.self) == text)
    }

    /// Random streams rich in the bytes that matter, in random chunks: SwiftTerm never starts a
    /// control string and never runs `CSI ... t`.
    @Test func randomStreamsNeverReachAControlString() {
        let alphabet: [UInt8] = [
            0x1B, 0x1B, 0x1B, 0x5B, 0x5D, 0x50, 0x58, 0x5E, 0x5F, 0x5C, 0x9B, 0x9C, 0x9D, 0x90,
            0x98, 0x9E, 0x9F, 0x80, 0x99, 0x18, 0x19, 0x1A, 0x07, 0x0A, 0x7F, 0x20, 0x28, 0x35,
            0x32, 0x3B, 0x3A, 0x3F, 0x31, 0x74, 0x41, 0x6D, 0xA0, 0xC2, 0xD8, 0xFF,
        ]
        var seed: UInt64 = 0x5EED_1234
        func next() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(truncatingIfNeeded: seed >> 33)
        }
        for round in 0..<20000 {
            var input: [UInt8] = []
            for _ in 0..<(next() % 48) {
                if next() % 16 == 0 {
                    input += Array(repeating: 0x31, count: next() % 80)
                } else {
                    input.append(alphabet[next() % alphabet.count])
                }
            }
            var chunks: [[UInt8]] = []
            var rest = input[...]
            while !rest.isEmpty {
                let n = 1 + next() % 8
                chunks.append(Array(rest.prefix(n)))
                rest = rest.dropFirst(n)
            }
            let r = check(chunks)
            if !r.safe {
                Issue.record("round \(round): \(input.map { String($0, radix: 16) })")
                return
            }
        }
    }
}
