import Foundation
import Testing

@testable import AviaryKit

/// The forward channel's frames and `forwardPorts` (ruling M1 of M5 wave 13, guest protocol 5).
/// `tests/fixtures/vsock/forward/frames.json` holds the bytes the Go side checks too.
@Suite struct PortForwardFrameTests {
    struct Fixture: Decodable {
        struct Open: Decodable {
            let port: Int
            let hex: String
        }
        struct Named: Decodable {
            let name: String
            let hex: String
        }
        struct Refused: Decodable {
            let reason: UInt8
            let hex: String
        }
        let open: [Open]
        let badOpen: [Named]
        let ready: String
        let refused: [Refused]
        let badAnswer: [Named]
    }

    static func fixture() throws -> Fixture {
        let url = GuestFixtures.folder.appending(path: "forward/frames.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    static func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    @Test func framesMatchTheFixture() throws {
        let f = try Self.fixture()
        #expect(!f.open.isEmpty && !f.badOpen.isEmpty && !f.refused.isEmpty && !f.badAnswer.isEmpty)
        for c in f.open {
            #expect(try PortForwardFrame.open(port: c.port) == Self.bytes(c.hex))
            #expect(try PortForwardFrame.decodeOpen(Self.bytes(c.hex)) == c.port)
        }
        for c in f.badOpen {
            #expect(throws: AviaryError.self, "\(c.name)") {
                try PortForwardFrame.decodeOpen(Self.bytes(c.hex))
            }
        }
        #expect(PortForwardFrame.ready == Self.bytes(f.ready))
        #expect(try PortForwardFrame.decodeAnswer(Self.bytes(f.ready)) == .ready)
        for c in f.refused {
            #expect(PortForwardFrame.refusedFrame(c.reason) == Self.bytes(c.hex))
            #expect(try PortForwardFrame.decodeAnswer(Self.bytes(c.hex)) == .refused(c.reason))
            #expect(PortForwardFrame.Refusal(rawValue: c.reason) != nil)
        }
        for c in f.badAnswer {
            #expect(throws: AviaryError.self, "\(c.name)") {
                try PortForwardFrame.decodeAnswer(Self.bytes(c.hex))
            }
        }
    }

    /// The host never builds an open frame for a port the guest would refuse.
    @Test func openRefusesPortsOutOfRange() {
        for port in [0, -1, 65536, Int(UInt32.max)] {
            #expect(throws: AviaryError.self) { try PortForwardFrame.open(port: port) }
        }
    }

    /// An oversized answer is refused from its header, before its payload would be read.
    @Test func answerHeaderBoundsThePayload() {
        #expect(throws: AviaryError.self) {
            try PortForwardFrame.answerPayloadLength(header: [0xff, 0xff, 0xff, 0xff, 0x03])
        }
        #expect(throws: AviaryError.self) {
            try PortForwardFrame.answerPayloadLength(header: [0, 0x10, 0, 0, 0x02])
        }
    }

    private static func run(_ ports: [Int]) -> ConfigureRun {
        var run = GuestFixtures.configureRun
        run.forwardPorts = ports
        return run
    }

    @Test func forwardPortsRoundTrip() throws {
        let run = Self.run([8080, 3000])
        let payload = try HostControlMessage.configureRun(run).payload()
        #expect(String(decoding: payload, as: UTF8.self).contains("\"forwardPorts\":[8080,3000]"))
        #expect(try HostControlMessage.decode(payload: payload) == .configureRun(run))
    }

    /// No forwarded port: no field, so a guest of protocol 4 reads the message.
    @Test func noForwardPortsSendsNoField() throws {
        let payload = try HostControlMessage.configureRun(GuestFixtures.configureRun).payload()
        #expect(!String(decoding: payload, as: UTF8.self).contains("forwardPorts"))
    }

    @Test func forwardPortsRefusals() throws {
        let seventeen = (1...17).map { 8000 + $0 }
        for ports in [seventeen, [0], [-1], [65536], [8080, 8080]] {
            #expect(throws: AviaryError.self, "\(ports)") {
                try HostControlMessage.configureRun(Self.run(ports)).payload()
            }
        }
        #expect(throws: Never.self) {
            try HostControlMessage.configureRun(Self.run(Array(seventeen.prefix(16)))).payload()
        }
        let payload = try HostControlMessage.configureRun(Self.run([8080])).payload()
        let text = String(decoding: payload, as: UTF8.self)
        for bad in ["\"forwardPorts\":[]", "\"forwardPorts\":[\"8080\"]", "\"forwardPorts\":8080"] {
            let changed = text.replacingOccurrences(of: "\"forwardPorts\":[8080]", with: bad)
            #expect(throws: AviaryError.self, "\(bad)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }
}
