import AviaryGateway
import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig
@testable import AviaryRuns

/// A policy is checked when it is read by a copy of the gateway's checks, since the settings cannot
/// call the gateway. Each value here gets the same answer from both.
@Suite struct PolicyNetworkAgreementTests {
    private func faults(_ network: String, build: Bool = false) throws -> [Diagnostic] {
        let body =
            build
            ? #"{"image": {"build": {"network": \#(network)}}}"#
            : #"{"run": {"network": \#(network)}}"#
        let node = try YamsParser().parse(
            Data(body.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml")
        ).root
        return build ? PolicyNetworkChecks.build(node) : PolicyNetworkChecks.run(node)
    }

    @Test(arguments: [
        "a.example", "*.a.example", "*.com", "com", "localhost", "a.localhost", "10.0.0.1",
        "API.example.com", "a.0x1f", "a.0xzz", "a.1e", "x-.example", "a..b", "1.example", "0x",
        String(repeating: "a", count: 64) + ".example",
        (0..<50).map { _ in "aaaaaa" }.joined(separator: "."),
    ])
    func hosts(_ host: String) throws {
        let gateway = (try? AllowRules.gatewayRule(ConfigRule(host: host, id: "a"))) != nil
        #expect(PolicyNetworkChecks.isHost(host) == gateway)
        #expect(try faults(#"{"allow": [{"id": "a", "host": "\#(host)"}]}"#).isEmpty == gateway)
    }

    @Test(arguments: [
        #"{"id": "mac-loopback-1", "host": "a.example"}"#,
        #"{"id": "\#(String(repeating: "a", count: 64))", "host": "a.example"}"#,
        #"{"id": "\#(String(repeating: "a", count: 65))", "host": "a.example"}"#,
        #"{"id": "a", "host": "a.example", "methods": ["GET", "TRACE"]}"#,
        #"{"id": "a", "host": "a.example", "methods": ["GET", "PUT"], "paths": ["/x/**"]}"#,
        #"{"id": "a", "host": "a.example", "paths": ["/\#(String(repeating: "x", count: 1024))"]}"#,
        #"{"id": "a", "host": "a.example", "maxRequestBytes": 1073741824}"#,
        #"{"id": "a", "host": "a.example", "maxRequestBytes": 1073741825}"#,
        #"{"id": "a", "host": "a.example", "name": "\#(String(repeating: "n", count: 129))"}"#,
    ])
    func rules(_ rule: String) throws {
        let read = try JSONDecoder().decode(ConfigRule.self, from: Data(rule.utf8))
        let gateway = (try? AllowRules.gatewayRule(read)) != nil
        #expect(try faults("{\"allow\": [\(rule)]}").isEmpty == gateway, "\(rule)")
    }

    @Test func theBypassList() {
        let patterns = [
            "a.example", "*.a.example", "b.a.example", "*.b.a.example", "*.example", "xa.example",
            "example", "*.com", "A.example",
        ]
        for a in patterns {
            #expect(PolicyNetworkChecks.isTooWide(a) == GatewayBypass.isTooWide(a), "\(a)")
            for b in patterns {
                #expect(
                    PolicyNetworkChecks.overlaps(a, b) == GatewayBypass.overlaps(a, b), "\(a) \(b)")
            }
        }
    }

    /// The table that ships in the app and the list here name the same countries.
    @Test func theCountries() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let table = try #require(
            GeoTable(
                data: Data(
                    contentsOf: root.appendingPathComponent(
                        "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin"))))
        #expect(
            PolicyNetworkChecks.countries == Set(table.codes.filter { table.isKnown(code: $0) }))
    }

    @Test(arguments: ["allowlist", "open", "blocked", "agent-mcp"])
    func theModeOfABuild(_ mode: String) throws {
        #expect(try faults("{\"mode\": \"\(mode)\"}", build: true).isEmpty == (mode == "allowlist"))
    }
}
