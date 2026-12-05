import AviaryKit
import Foundation
import Testing

@testable import AviaryGateway

/// The bypass list on the wire (ruling M7): the `start` frame carries `policy.bypass`, byte for
/// byte as the Go side encodes it, and a bad entry is refused before it is sent.
@Suite struct BypassWireTests {
    /// The fixture is shared with the Go side (gateway/internal/wire/bypass_test.go).
    @Test func fixtureBytesMatchTheGoSide() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("tests/fixtures/gateway/start-bypass.json")
        let want = try Data(contentsOf: url)
        let start = GatewayStart(
            mode: .allowlist, names: ["api.bank.example", "pinned.example"],
            policy: GatewayPolicy(
                deny: ["evil.example"], bypass: ["*.bank.example", "pinned.example"]))
        let frame = try GatewayWire.frame(.start(start)).bytes
        #expect(Array(frame.dropFirst(4)) == Array(want))
    }

    @Test func anEmptyListIsSent() throws {
        let frame = try GatewayWire.frame(.start(GatewayStart(mode: .open))).bytes
        let text = String(decoding: frame.dropFirst(4), as: UTF8.self)
        #expect(text.hasSuffix(",\"allowPrivate\":[],\"bypass\":[]}}}"))
    }

    /// Security negative test: an address, a URL, a port, a bare or inner star, an empty entry
    /// and a list over the limit are refused.
    @Test func badEntriesAreRefused() {
        let many = Array(repeating: "a.example", count: GatewayWire.maxBypassEntries + 1)
        let bad: [[String]] = [
            ["93.184.216.34"], ["https://bank.example"], ["bank.example:443"], ["*"],
            ["a.*.example"], [""], many,
        ]
        for list in bad {
            let start = GatewayStart(mode: .open, policy: GatewayPolicy(bypass: list))
            #expect(throws: GatewayWireError.self) {
                _ = try GatewayWire.frame(.start(start))
            }
        }
    }
}
