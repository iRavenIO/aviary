import AviaryCredentials
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

/// The cookie frames of the agent browser: `browser-cookies` to av-injector and the
/// record `browser-cookie-seen` from it.
@Suite struct BrowserCookieWireTests {
    static let real = "SessReal-0123456789"
    static let placeholder = "avs_" + String(repeating: "Ab1", count: 10) + "Xy"

    static func seenPayload(
        scope: String = "run-01abc", value: String = real, placeholder: String = placeholder
    ) -> [UInt8] {
        Array(
            #"{"version":1,"type":"browser-cookie-seen","body":{"scope":"\#(scope)","site":"example.com","host":"www.example.com","name":"sid","placeholder":"\#(placeholder)","value":"\#(value)","attrs":"Path=/; Secure"}}"#
                .utf8)
    }

    @Test func theRecordDecodes() throws {
        let message = try GatewayWire.decodeRecord(Self.seenPayload())
        guard case .browserCookieSeen(let seen) = message else {
            Issue.record("not a cookie record")
            return
        }
        #expect(seen.scope == "run-01abc")
        #expect(seen.cookie.site == "example.com")
        #expect(seen.cookie.value?.withBytes { Array($0) } == Array(Self.real.utf8))
        #expect(message.typeName == "browser-cookie-seen")
        // Negative: the value is in no description.
        #expect(!String(describing: seen).contains("SessReal"))
        #expect(!String(describing: message).contains("SessReal"))
        #expect(GatewayHelper.injector.recordTypes.contains("browser-cookie-seen"))
        #expect(!GatewayHelper.proxy.recordTypes.contains("browser-cookie-seen"))
        #expect(!GatewayHelper.netstack.recordTypes.contains("browser-cookie-seen"))
    }

    /// Negative: a bad scope, a short value, a value equal to the placeholder, or a bad
    /// placeholder is refused, and no error names the value. An empty value is a removal, but still needs a placeholder.
    @Test func badRecordsAreRefused() throws {
        let removal = try GatewayWire.decodeRecord(Self.seenPayload(value: ""))
        guard case .browserCookieSeen(let seen) = removal else {
            Issue.record("not a cookie record")
            return
        }
        #expect(seen.cookie.value == nil && seen.cookie.placeholder == Self.placeholder)
        let cases: [[UInt8]] = [
            Self.seenPayload(scope: "project-xyz"),
            Self.seenPayload(scope: "../all"),
            Self.seenPayload(value: "short"),
            Self.seenPayload(value: "", placeholder: "avs_short"),
            Self.seenPayload(value: "has;semicolon-long"),
            Self.seenPayload(value: Self.placeholder),
            Self.seenPayload(placeholder: "avs_short"),
        ]
        for payload in cases {
            do {
                _ = try GatewayWire.decodeRecord(payload)
                Issue.record("accepted \(String(decoding: payload, as: UTF8.self))")
            } catch {
                #expect(!String(describing: error).contains("SessReal"))
                #expect(!String(describing: error).contains("semicolon"))
            }
        }
    }

    @Test func theCookiesFrameHasTheGoForm() throws {
        let frame = try GatewayWire.frame(
            .browserCookies(
                GatewayBrowserCookies(
                    scope: "project-0123456789abcdef", run: true,
                    items: [
                        GatewayBrowserCookie(
                            site: "example.com", host: "www.example.com", name: "sid",
                            placeholder: Self.placeholder, value: try Secret(text: Self.real),
                            attrs: "Path=/"),
                        GatewayBrowserCookie(
                            site: "example.com", host: "www.example.com", name: "old",
                            placeholder: "avs_" + String(repeating: "z", count: 32), value: nil,
                            attrs: ""),
                    ])))
        let text = String(decoding: frame.bytes.dropFirst(4), as: UTF8.self)
        #expect(
            text
                == #"{"version":1,"type":"browser-cookies","body":{"scope":"project-0123456789abcdef","run":true,"items":[{"site":"example.com","host":"www.example.com","name":"sid","placeholder":"\#(Self.placeholder)","value":"\#(Self.real)","attrs":"Path=/"},{"site":"example.com","host":"www.example.com","name":"old","placeholder":"avs_zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz","value":"","attrs":""}]}}"#
        )
        frame.wipe()
        #expect(frame.bytes.allSatisfy { $0 == 0 })
    }

    /// `clear-browser-scope` has the Go form, with an empty list for a whole
    /// scope; a bad scope or a host pattern is refused.
    @Test func theClearFrameHasTheGoForm() throws {
        let one = try GatewayWire.frame(
            .clearBrowserScope(
                GatewayBrowserClear(scope: "project-0123456789abcdef", sites: ["example.com"])))
        #expect(
            String(decoding: one.bytes.dropFirst(4), as: UTF8.self)
                == #"{"version":1,"type":"clear-browser-scope","body":{"scope":"project-0123456789abcdef","sites":["example.com"]}}"#
        )
        let all = try GatewayWire.frame(.clearBrowserScope(GatewayBrowserClear(scope: "all")))
        #expect(
            String(decoding: all.bytes.dropFirst(4), as: UTF8.self)
                == #"{"version":1,"type":"clear-browser-scope","body":{"scope":"all","sites":[]}}"#)
        for bad in [
            GatewayBrowserClear(scope: "project-ABC"),
            GatewayBrowserClear(scope: "all", sites: ["*.example.com"]),
            GatewayBrowserClear(scope: "all", sites: [""]),
        ] {
            #expect(throws: GatewayWireError.self) {
                _ = try GatewayWire.frame(.clearBrowserScope(bad))
            }
        }
    }

    /// Negative: a frame for a scope that is not an id, or one placeholder twice, is refused.
    @Test func badCookieFramesAreRefused() throws {
        let item = GatewayBrowserCookie(
            site: "example.com", host: "www.example.com", name: "sid",
            placeholder: Self.placeholder, value: nil, attrs: "")
        for frame in [
            GatewayBrowserCookies(scope: "project-ABC", run: true, items: []),
            GatewayBrowserCookies(scope: "all", run: false, items: [item, item]),
        ] {
            #expect(throws: GatewayWireError.self) {
                _ = try GatewayWire.frame(.browserCookies(frame))
            }
        }
    }

    /// Negative (missing test 4): the gateway's record reader sends
    /// `browser-cookie-seen` to the cookie sink only, never to the records (the trace) or the
    /// log. This goes through `RunGateway.readerEvent`, not `RecordSink`'s own guard.
    @Test func theReaderSendsCookieRecordsToTheSinkOnly() throws {
        let records = Mutex<[GatewayRecord]>([])
        let logs = Mutex<[String]>([])
        let gateway = RunGateway(
            runID: "run-01abc", log: { line in logs.withLock { $0.append(line) } },
            records: { record in records.withLock { $0.append(record) } }, onStopped: { _ in },
            options: RunGatewayOptions())
        let message = try GatewayWire.decodeRecord(Self.seenPayload())
        // No sink: the record is dropped, still never traced.
        gateway.readerEvent(.injector, .record(message))
        let sunk = Mutex<[GatewayBrowserCookieSeen]>([])
        gateway.setBrowserCookieSink { seen in sunk.withLock { $0.append(seen) } }
        gateway.readerEvent(.injector, .record(message))
        #expect(sunk.withLock { $0.count } == 1)
        #expect(records.withLock { $0.isEmpty })
        #expect(!logs.withLock { $0.joined() }.contains("SessReal"))
    }
}

/// A model gateway between the daemon and `av-proxy`.
@Suite struct ModelGatewayWireTests {
    private static func sent(_ change: (inout GatewayRule) -> Void) throws -> String {
        var rule = GatewayRule(
            id: "m", host: "models.example.com", port: 443, methods: ["POST"],
            paths: ["/huginn/v1/messages"], credential: "anthropic", maxRequestBytes: 5,
            schema: "anthropic-messages")
        rule.modelGateway = GatewayModelGateway(
            provider: "api.anthropic.com", base: "/huginn", run: "run_A", ceiling: 500)
        change(&rule)
        var start = GatewayStart(mode: .allowlist)
        start.policy.rules = [rule]
        return String(decoding: try GatewayWire.frame(.start(start)).bytes, as: UTF8.self)
    }

    @Test func aRuleSaysWhatItStandsFor() throws {
        #expect(
            try Self.sent { _ in }.contains(
                #""modelGateway":{"for":"api.anthropic.com","base":"/huginn","run":"run_A","ceiling":500}}"#
            ))
        let plain = try Self.sent { $0.modelGateway?.ceiling = nil }
        #expect(plain.contains(#""run":"run_A"}}"#))
        #expect(throws: (any Error).self) { try Self.sent { $0.paths = ["/v1/messages"] } }
        #expect(throws: (any Error).self) { try Self.sent { $0.host = "*.example.com" } }
        #expect(throws: (any Error).self) { try Self.sent { $0.schema = nil } }
    }

    @Test func aReachedCeilingGoesToTheRun() throws {
        let told = Mutex<[String]>([])
        let gateway = RunGateway(
            runID: "run-01abc", log: { _ in }, records: { _ in Issue.record("in the trace") },
            onStopped: { _ in }, options: RunGatewayOptions(),
            onModelGatewayCeiling: { of in told.withLock { $0.append(of) } })
        func decoded(_ body: String) throws -> GatewayRecordMessage {
            try GatewayWire.decodeRecord(
                Array(#"{"version":1,"type":"model-gateway-ceiling","body":\#(body)}"#.utf8))
        }
        gateway.readerEvent(.proxy, .record(try decoded(#"{"of":"run"}"#)))
        gateway.readerEvent(.proxy, .record(try decoded("{}")))
        #expect(told.withLock { $0 } == ["run", ""])
        #expect(throws: (any Error).self) { try decoded(#"{"of":"a b"}"#) }
        #expect(throws: (any Error).self) { try decoded(#"{"x":1}"#) }
    }
}

/// `run.maxModelCalls` between the daemon and `av-proxy`.
@Suite struct ModelCallLimitWireTests {
    private static func payload(_ body: String) -> [UInt8] {
        Array(#"{"version":1,"type":"model-call-limit","body":\#(body)}"#.utf8)
    }

    @Test func theStartCarriesTheLimitOnlyWhenOneIsSet() throws {
        func sent(_ most: Int?) throws -> String {
            var start = GatewayStart(mode: .allowlist)
            start.maxModelCalls = most
            return String(
                decoding: try GatewayWire.frame(.start(start)).bytes, as: UTF8.self)
        }
        #expect(try sent(7).contains(#""maxModelCalls":7"#))
        #expect(try !sent(nil).contains("maxModelCalls"))
    }

    @Test func theWordOfTheProxyGoesToTheRunAndNotToTheTrace() throws {
        let records = Mutex(0)
        let told = Mutex(0)
        let gateway = RunGateway(
            runID: "run-01abc", log: { _ in }, records: { _ in records.withLock { $0 += 1 } },
            onStopped: { _ in }, options: RunGatewayOptions(),
            onModelCallLimit: { told.withLock { $0 += 1 } })
        let message = try GatewayWire.decodeRecord(Self.payload(#"{"limit":3}"#))
        #expect(message == .modelCallLimit(3))
        gateway.readerEvent(.proxy, .record(message))
        #expect(told.withLock { $0 } == 1)
        #expect(records.withLock { $0 } == 0)
    }

    @Test(arguments: [
        "{}", #"{"limit":0}"#, #"{"limit":1000001}"#, #"{"limit":3,"x":1}"#, #"{"limit":"3"}"#,
    ])
    func aBadWordIsRefused(body: String) {
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.decodeRecord(Self.payload(body))
        }
    }
}
