import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 17 (M5 wave 13, rulings M1 to M4, M7): the keys of ports, the firewall and the bypass
/// list, the start request's run-level lists and the state of a forwarded port.
final class XPCPortsFirewallTests: XCTestCase {
    private let runId = "run_01JD0000000000000000000000"

    func testTheNewKeysAreSavableLists() {
        let keys: [RunSettingKey] = [
            .ports, .networkDeny, .networkBlockAddresses, .networkBlockCountries,
            .networkTLSPassthrough,
        ]
        XCTAssertEqual(
            keys.map(\.rawValue),
            [
                "run.ports", "run.network.deny", "run.network.blockAddresses",
                "run.network.blockCountries", "run.network.tlsPassthrough",
            ])
        for key in keys {
            XCTAssertTrue(key.isSavable, key.rawValue)
            XCTAssertTrue(key.isList, key.rawValue)
        }
        XCTAssertFalse(RunSettingKey.networkAllow.isSavable)
        XCTAssertTrue(RunSettingKey.networkAllow.isList)
        XCTAssertEqual(
            RunSettingKey.allCases.filter(\.keepsEmptyList),
            [.networkBlockCountries, .agentMcpAllow])
    }

    func testOldStartRequestsDecodeAndTheNewFieldsRoundTrip() throws {
        // A protocol 16 encoding has none of the new fields.
        let old = Data(
            #"{"agentId":"claude-code","projectRoot":"/p","workingFolder":"/p","columns":80,"rows":24,"term":"xterm-256color","environment":{},"arguments":[],"stdin":"tty","stdout":"tty","stderr":"tty","volumes":["/v"]}"#
                .utf8)
        let decoded = try JSONDecoder().decode(StartRunRequest.self, from: old)
        XCTAssertEqual(decoded.volumes, ["/v"])
        XCTAssertNil(decoded.ports)
        XCTAssertNil(decoded.deny)
        XCTAssertNil(decoded.blockAddresses)
        XCTAssertNil(decoded.blockCountries)
        XCTAssertNil(decoded.bypass)

        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/p", workingFolder: "/p",
            ports: ["3000", "8080:3000"], deny: ["a.example.com"], blockAddresses: ["10.0.0.0/8"],
            blockCountries: [], bypass: ["*.b.example.com"])
        let back = try JSONDecoder().decode(
            StartRunRequest.self, from: try JSONEncoder().encode(request))
        XCTAssertEqual(back, request)
        // An empty list is kept apart from an absent one.
        XCTAssertEqual(back.blockCountries, [])
    }

    func testHostPatternForm() {
        for good in [
            "a.com", "api.example.com", "*.example.com", "x", "a-b.c-d.e", "1.2.3.4",
            String(repeating: "a", count: 63) + ".com",
        ] {
            XCTAssertTrue(ProjectSettingLimits.isHostPatternForm(good), good)
        }
        for bad in [
            "", "*", "*.", "*.*.a.com", "a..b", ".a.com", "a.com.", "-a.com", "a-.com", "a b.com",
            "a_b.com", "évil.com", "a.com:443", "https://a.com", "a.com/", "a.com\u{202E}",
            String(repeating: "a", count: 64) + ".com",
            Array(repeating: String(repeating: "a", count: 60), count: 5).joined(separator: "."),
        ] {
            XCTAssertFalse(ProjectSettingLimits.isHostPatternForm(bad), bad.debugDescription)
        }
    }

    // MARK: The state of a forwarded port (ruling M1)

    func testPortForwardStateRoundTripsThroughItsEvent() throws {
        guard RunID(rawValue: runId) != nil else { throw XCTSkip("the run id form changed") }
        for state in PortForwardState.State.allCases {
            let value = PortForwardState(
                runId: runId, macPort: 8080, guestPort: 3000, state: state,
                reason: state == .inUse ? "the port is in use" : "")
            let event = try XCTUnwrap(value.event(at: 9), state.rawValue)
            XCTAssertEqual(event.kind, .system)
            XCTAssertEqual(event.status, state == .inUse || state == .failed ? .error : .ok)
            XCTAssertTrue(event.summary.contains("8080"))
            let coded = try JSONDecoder().decode(Event.self, from: try JSONEncoder().encode(event))
            XCTAssertEqual(PortForwardState(event: coded), value)
            let json = try JSONDecoder().decode(
                PortForwardState.self, from: try JSONEncoder().encode(value))
            XCTAssertEqual(json, value)
        }
        XCTAssertEqual(
            Set(PortForwardState.State.allCases.map(\.rawValue)),
            ["listening", "inUse", "failed", "closed"])
        let first = try XCTUnwrap(
            PortForwardState(runId: runId, macPort: 8080, guestPort: 3000, state: .listening)
                .event(at: 1))
        let second = try XCTUnwrap(
            PortForwardState(runId: runId, macPort: 8080, guestPort: 3000, state: .closed)
                .event(at: 2))
        XCTAssertEqual(PortForwardState.states(in: [first, second]).count, 2)
        XCTAssertEqual(PortForwardState.latest(in: [first, second])[8080]?.state, .closed)
    }

    /// Security negative: a port state that the daemon did not write (another source or trust,
    /// for example a system event of `av-proxy`) is never taken for one.
    func testPortForwardStateFromAnotherSourceOrTrustIsIgnored() throws {
        guard RunID(rawValue: runId) != nil else { throw XCTSkip("the run id form changed") }
        let event = try XCTUnwrap(
            PortForwardState(runId: runId, macPort: 8080, guestPort: 3000, state: .listening)
                .event(at: 1))
        XCTAssertNotNil(PortForwardState(event: event))
        for source in EventSource.allCases where source != .hostVM {
            var forged = event
            forged.source = source
            XCTAssertNil(PortForwardState(event: forged), source.rawValue)
        }
        for trust in Trust.allCases where trust != .host {
            var forged = event
            forged.trust = trust
            XCTAssertNil(PortForwardState(event: forged), trust.rawValue)
        }
        var other = event
        other.kind = .tool
        XCTAssertNil(PortForwardState(event: other))
    }

    /// Security negative: values out of their limits are neither sent nor read.
    func testPortForwardStateRefusesWhatBreaksItsLimits() throws {
        guard RunID(rawValue: runId) != nil else { throw XCTSkip("the run id form changed") }
        let bad: [PortForwardState] = [
            .init(runId: "../x", macPort: 8080, guestPort: 3000, state: .listening),
            .init(runId: runId, macPort: 80, guestPort: 3000, state: .listening),
            .init(runId: runId, macPort: 1023, guestPort: 3000, state: .listening),
            .init(runId: runId, macPort: 65536, guestPort: 3000, state: .listening),
            .init(runId: runId, macPort: 8080, guestPort: 0, state: .listening),
            .init(runId: runId, macPort: 8080, guestPort: 65536, state: .listening),
            .init(
                runId: runId, macPort: 8080, guestPort: 3000, state: .failed,
                reason: String(repeating: "r", count: PortForwardState.maxReasonBytes + 1)),
            .init(
                runId: runId, macPort: 8080, guestPort: 3000, state: .failed, reason: "a\u{1B}[2J"),
            .init(
                runId: runId, macPort: 8080, guestPort: 3000, state: .failed, reason: "a\u{202E}b"),
        ]
        for value in bad {
            XCTAssertNotNil(value.violation, "\(value)")
            XCTAssertNil(value.event(at: 1), "\(value)")
        }
        // The same breaks, forged straight into an event's attrs, are not read either.
        let good = try XCTUnwrap(
            PortForwardState(runId: runId, macPort: 8080, guestPort: 3000, state: .listening)
                .event(at: 1))
        let forgedAttrs: [RecordJSON] = [
            .object([
                "note": .string(PortForwardState.note), "macPort": .int(22),
                "guestPort": .int(22), "state": .string("listening"), "reason": .string(""),
            ]),
            .object([
                "note": .string(PortForwardState.note), "macPort": .int(8080),
                "guestPort": .int(3000), "state": .string("open"), "reason": .string(""),
            ]),
            .object([
                "note": .string(PortForwardState.note), "macPort": .int(8080),
                "guestPort": .int(3000), "state": .string("listening"),
                "reason": .string("x\u{7}"),
            ]),
            .object([
                "note": .string(PortForwardState.note), "macPort": .int(8080),
                "guestPort": .int(3000), "state": .string("listening"),
            ]),
            .object([
                "note": .string(MacCopyChange.note), "macPort": .int(8080),
                "guestPort": .int(3000), "state": .string("listening"), "reason": .string(""),
            ]),
        ]
        for attrs in forgedAttrs {
            var forged = good
            forged.attrs = attrs
            XCTAssertNil(PortForwardState(event: forged))
        }
    }
}
