import AviaryCredentials
import Foundation
import Testing

@testable import AviaryGateway

/// The fake secret every test looks for, the same as the Go tests'. It is not a credential.
let secretMarker = "MARKERSECRET-4f1c9e2a7b"

/// Test certificates made with openssl for "Aviary Run run-test-1". Their keys were thrown away.
enum TestCertificates {
    static let runID = "run-test-1"

    /// A CA for an ECDSA P-256 key.
    static let valid = """
        -----BEGIN CERTIFICATE-----
        MIIBdTCCARqgAwIBAgIUUdJXGd2TIzAssipOmqlEKuArEi4wCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVzdC0xMB4XDTI2MTIwMjExNTkw
        MFoXDTM2MTEyOTExNTkwMFowIDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVz
        dC0xMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEeQXK5xEc3YR9f1VMzkEeSpVd
        zHIGb2ly3IGik0p5hzpC2mGmPTUqwmDjBhTF76/z93qCy5j+bBZoorLXshAOuaMy
        MDAwHQYDVR0OBBYEFDnfxGgj5HIfoWvirzyFhaq5xotFMA8GA1UdEwEB/wQFMAMB
        Af8wCgYIKoZIzj0EAwIDSQAwRgIhALhEgMUt4W2d43cUCY61eHmjHwJuHLb73z2B
        UM18Mta8AiEAw9hJBZDqv5u8li+pEGRaMOoLge9PCErqc2ogg4K0XAw=
        -----END CERTIFICATE-----

        """

    /// A CA for a P-384 key.
    static let p384 = """
        -----BEGIN CERTIFICATE-----
        MIIBsTCCATegAwIBAgIUcR8P3JycQUpJvaDFyoudXChWf3gwCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVzdC0xMB4XDTI2MTIwMjExNTkw
        MFoXDTM2MTEyOTExNTkwMFowIDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVz
        dC0xMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEeEdDQ1WdYgDLP7KBNQLgYB9SdrmC
        GthqWh8ymHgiepbdq3CVpAECrv15FFCBGEsTiY9oxBgxONAKCsI5Wp6i6aqnsxvL
        vweOTEtfaZP+4zJ90D+G595lxpIIKsYF9UE/ozIwMDAdBgNVHQ4EFgQUh2076acc
        4RWGykGyhmCCrzo4BSEwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNoADBl
        AjBWgW76FSeLiYVX2nxcLs89Vnz6vqT06GqMCkxjJ92LccwtntttTjXMragOsAIQ
        4coCMQC0xIku2VJd2OJsKty1MikbVaD6d7pfgmXruCg4/bKRsY0toh/o34SBG+AQ
        McjJPFE=
        -----END CERTIFICATE-----

        """

    /// Not a CA: basic constraints CA:FALSE.
    static let notCA = """
        -----BEGIN CERTIFICATE-----
        MIIBcTCCARegAwIBAgIUGuEd17RPc/h6HlppQmXxPPvjE7IwCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVzdC0xMB4XDTI2MTIwMjExNTkw
        NVoXDTM2MTEyOTExNTkwNVowIDEeMBwGA1UEAwwVQXZpYXJ5IFJ1biBydW4tdGVz
        dC0xMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEyuVj97HeTcf6A9aH8nKZKVwD
        9gfZiq2516rxmHNUOq0ZgClvWL9YJKYJ3yS4lNjQB7wwmSI2Tw7o0QRuzacvtaMv
        MC0wHQYDVR0OBBYEFA8mQcd6j/Jpm4caaTG+SDay2xdFMAwGA1UdEwEB/wQCMAAw
        CgYIKoZIzj0EAwIDSAAwRQIhALNEBdtpxMYXYeIjXH2DEnQx4LIA/W7pGuRRlQRx
        Yr+7AiB8xqApUxZdVCFHBy7rwY/kiDQ9aQ3GQlaWbtABQcRYTQ==
        -----END CERTIFICATE-----

        """
}

/// A record payload: `{"version":1,"type":<type>,"body":<body>}`.
func recordJSON(_ type: String, _ body: String) -> [UInt8] {
    Array("{\"version\":1,\"type\":\"\(type)\",\"body\":\(body)}".utf8)
}

/// A JSON string literal of `text`.
func jsonString(_ text: String) -> String {
    let data = try! JSONSerialization.data(
        withJSONObject: [text], options: [.withoutEscapingSlashes])
    let array = String(decoding: data, as: UTF8.self)
    return String(array.dropFirst().dropLast())
}

func caRecord(_ pem: String) -> [UInt8] {
    recordJSON("ca-certificate", "{\"certificate\":\(jsonString(pem))}")
}

let connectionBody = """
    {"id":1,"startTs":1764633600000000,"endTs":1764633601000000,"protocol":"https",\
    "visibility":"inspected","name":"api.anthropic.com","address":"198.18.0.5","port":443,\
    "sni":"api.anthropic.com","alpn":"h2","bytesUp":10,"bytesDown":20,"packetsUp":1,\
    "packetsDown":2,"status":"completed","ruleId":"anthropic-messages"}
    """

let exchangeBody = """
    {"id":2,"connectionId":1,"ts":1764633600000000,"method":"GET","host":"10.0.0.1",\
    "path":"/","bytesUp":0,"bytesDown":0,"decision":"blocked","reason":"address not allowed"}
    """

let dropBody = #"{"counters":[{"kind":"ipv6","packets":3,"firstTs":1,"lastTs":2}]}"#

let alertBody = """
    {"ts":1764633600000000,"kind":"placeholder-misuse","host":"evil.example","slot":"anthropic",\
    "connectionId":1,"exchangeId":2,"detail":"placeholder sent to a host outside its rule"}
    """

private func refusal(_ payload: [UInt8]) -> GatewayWireError? {
    do {
        _ = try GatewayWire.decodeRecord(payload)
        return nil
    } catch {
        return error
    }
}

private func sampleRule() -> GatewayRule {
    GatewayRule(
        id: "anthropic-messages", name: "Claude API", host: "api.anthropic.com", port: 443,
        methods: ["POST"], paths: ["/v1/messages", "/v1/*/count", "/v2/**"],
        credential: "anthropic", maxRequestBytes: 32 << 20, schema: "anthropic-messages")
}

private func text(_ frame: GatewayFrame) -> String {
    String(decoding: frame.bytes.dropFirst(4), as: UTF8.self)
}

@Suite struct GatewayWireTests {

    // MARK: Frames and control messages

    @Test func stopIsTheByteFixtureOfGo() throws {
        let frame = try GatewayWire.frame(.stop(reason: nil))
        let json = Array(#"{"version":1,"type":"stop","body":{}}"#.utf8)
        #expect(frame.bytes == [0, 0, 0, 0x25] + json)
        let split = try GatewayWire.splitFrame(frame.bytes + [9])
        #expect(split.payload == json)
        #expect(split.rest == [9])
        #expect(
            text(try GatewayWire.frame(.stop(reason: "run ended")))
                == #"{"version":1,"type":"stop","body":{"reason":"run ended"}}"#)
    }

    /// The gateway records an SSH connection with its own protocol name.
    @Test func everyProtocolTheGatewayRecordsIsAccepted() {
        for name in ["http", "https", "ssh", "dns", "tcp", "udp"] {
            let body = connectionBody.replacingOccurrences(of: #""https""#, with: "\"\(name)\"")
            #expect(refusal(recordJSON("connection", body)) == nil, "\(name)")
        }
    }

    @Test func startMatchesTheGoEncoderFieldForField() throws {
        let start = GatewayStart(
            mode: .allowlist, names: ["api.anthropic.com", "*.npmjs.org"],
            policy: GatewayPolicy(
                rules: [sampleRule()], deny: ["evil.example"], allowPrivate: ["10.1.0.0/16"],
                bypass: ["*.bank.example", "pinned.example"]))
        #expect(
            text(try GatewayWire.frame(.start(start)))
                == """
                {"version":1,"type":"start","body":{"mode":"allowlist","names":["api.anthropic.com",\
                "*.npmjs.org"],"policy":{"rules":[{"id":"anthropic-messages","name":"Claude API",\
                "protocol":"http","host":"api.anthropic.com","port":443,"methods":["POST"],\
                "paths":["/v1/messages","/v1/*/count","/v2/**"],"credential":"anthropic",\
                "maxRequestBytes":33554432,"schema":"anthropic-messages"}],"deny":["evil.example"],\
                "allowPrivate":["10.1.0.0/16"],"bypass":["*.bank.example","pinned.example"]}}}
                """)
        #expect(
            text(try GatewayWire.frame(.start(GatewayStart(mode: .open))))
                == """
                {"version":1,"type":"start","body":{"mode":"open","names":[],"policy":{"rules":[],\
                "deny":[],"allowPrivate":[],"bypass":[]}}}
                """)
        #expect(
            text(
                try GatewayWire.frame(
                    .allowRule(GatewayRule(id: "extra", host: "example.com"))))
                    == """
                    {"version":1,"type":"allow-rule","body":{"rule":{"id":"extra","protocol":"http",\
                    "host":"example.com","maxRequestBytes":1048576}}}
                    """)
    }

    @Test func injectorConfigCarriesTheSecretOnlyInTheFrame() throws {
        let credential = GatewayCredential(
            slot: "anthropic", header: "x-api-key",
            placeholder: "avx_ph_anthropic_0123456789abcdef",
            secret: try Secret(text: secretMarker))
        let frame = try GatewayWire.frame(
            .injectorConfig(
                GatewayInjectorConfig(
                    credentials: [credential], allowPrivate: ["192.168.5.0/24", "fd00::/8"])))
        #expect(
            text(frame)
                == """
                {"version":1,"type":"injector-config","body":{"credentials":[{"slot":"anthropic",\
                "kind":"header","header":"x-api-key","placeholder":"avx_ph_anthropic_0123456789abcdef",\
                "secret":"\(secretMarker)"}],"allowPrivate":["192.168.5.0/24","fd00::/8"],"blockRanges":0}}
                """)
        // A key of the person carries its own hosts; without one it is not sent.
        var key = credential
        key.kind = .authorization
        key.header = ""
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.frame(.injectorConfig(GatewayInjectorConfig(credentials: [key])))
        }
        key.hosts = ["api.github.com", "github.com"]
        let keyFrame = text(
            try GatewayWire.frame(.injectorConfig(GatewayInjectorConfig(credentials: [key]))))
        #expect(keyFrame.contains(#""kind":"authorization","placeholder""#))
        #expect(keyFrame.contains(#""hosts":["api.github.com","github.com"]}]"#))
        key.hosts = ["*.github.com"]
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.frame(.injectorConfig(GatewayInjectorConfig(credentials: [key])))
        }
        // The number of firewall ranges goes with the config, inside the limit.
        let counted = try GatewayWire.frame(.injectorConfig(GatewayInjectorConfig(blockRanges: 7)))
        #expect(text(counted).hasSuffix(#""allowPrivate":[],"blockRanges":7}}"#))
        for bad in [-1, GatewayWire.maxBlockRanges + 1] {
            #expect(throws: GatewayWireError.self) {
                try GatewayWire.frame(.injectorConfig(GatewayInjectorConfig(blockRanges: bad)))
            }
        }
        // Nothing that prints shows the secret.
        for printed in [
            "\(frame)", String(describing: credential), String(reflecting: credential),
            "\(GatewayControl.injectorConfig(GatewayInjectorConfig(credentials: [credential])))",
        ] {
            #expect(!printed.contains(secretMarker))
        }
    }

    @Test func controlMessagesOutsideTheLimitsAreNotSent() throws {
        let secret = try Secret(text: secretMarker)
        let bad: [GatewayControl] = [
            .allowRule(GatewayRule(id: "Upper", host: "example.com")),
            .allowRule(GatewayRule(id: "r", host: "localhost")),
            .allowRule(GatewayRule(id: "r", host: "10.0.0.1")),
            .allowRule(GatewayRule(id: "r", host: "example.com", port: 70000)),
            .allowRule(GatewayRule(id: "r", networkProtocol: "tcp", host: "example.com")),
            .allowRule(GatewayRule(id: "r", host: "example.com", paths: ["/a/**/b"])),
            .allowRule(GatewayRule(id: "r", host: "example.com", methods: ["get"])),
            .start(GatewayStart(mode: .open, policy: GatewayPolicy(allowPrivate: ["10.1.0.1/16"]))),
            .start(
                GatewayStart(
                    mode: .open,
                    policy: GatewayPolicy(rules: [
                        GatewayRule(id: "a", host: "a.example"),
                        GatewayRule(id: "a", host: "b.example"),
                    ]))),
            .injectorConfig(
                GatewayInjectorConfig(credentials: [
                    GatewayCredential(
                        slot: "s", header: "x-key", placeholder: "short", secret: secret)
                ])),
            .injectorConfig(
                GatewayInjectorConfig(credentials: [
                    GatewayCredential(
                        slot: "s", kind: .basic, header: "x-key",
                        placeholder: "avx_ph_s_0123456789abcdef", secret: secret)
                ])),
            .injectorConfig(
                GatewayInjectorConfig(credentials: [
                    GatewayCredential(
                        slot: "s", header: "x-key", placeholder: secretMarker,
                        secret: secret)
                ])),
            .stop(reason: "line\nbreak"),
        ]
        for message in bad {
            do {
                _ = try GatewayWire.frame(message)
                Issue.record("sent: \(message)")
            } catch {
                #expect(error.kind == .invalid)
                #expect(!"\(error)".contains(secretMarker))
            }
        }
    }

    @Test func framesOutsideTheLimitsAreRefused() {
        #expect(throws: GatewayWireError(.emptyFrame, "")) {
            try GatewayWire.splitFrame([0, 0, 0, 0])
        }
        #expect(throws: GatewayWireError(.frameTooLarge, "")) {
            try GatewayWire.splitFrame([0, 0x10, 0, 1])
        }
        #expect(throws: GatewayWireError(.truncated, "")) {
            try GatewayWire.splitFrame([0, 0, 0, 5, 0x7B])
        }
        #expect(throws: GatewayWireError(.truncated, "")) { try GatewayWire.splitFrame([0, 0]) }
        #expect(throws: GatewayWireError(.emptyFrame, "")) { try GatewayWire.frame(payload: []) }
        #expect(
            refusal([UInt8](repeating: 0x20, count: GatewayWire.maxFrameBytes + 1))?.kind
                == .frameTooLarge)
    }

    // MARK: Records

    @Test func everyRecordTypeDecodes() throws {
        guard
            case .connection(let c) = try GatewayWire.decodeRecord(
                recordJSON("connection", connectionBody))
        else {
            Issue.record("not a connection")
            return
        }
        #expect(c.id == 1 && c.port == 443 && c.alpn == "h2" && c.endTs == 1_764_633_601_000_000)
        guard
            case .exchange(let e) = try GatewayWire.decodeRecord(
                recordJSON("exchange", exchangeBody))
        else {
            Issue.record("not an exchange")
            return
        }
        #expect(e.decision == "blocked" && e.status == 0 && e.host == "10.0.0.1")
        #expect(
            try GatewayWire.decodeRecord(recordJSON("drop-counters", dropBody))
                == .dropCounters([
                    GatewayDropCounter(kind: "ipv6", packets: 3, firstTs: 1, lastTs: 2)
                ]))
        #expect(
            try GatewayWire.decodeRecord(recordJSON("drop-counters", #"{"counters":[]}"#))
                == .dropCounters([]))
        guard case .alert(let a) = try GatewayWire.decodeRecord(recordJSON("alert", alertBody))
        else {
            Issue.record("not an alert")
            return
        }
        #expect(a.slot == "anthropic" && a.exchangeId == 2)
        #expect(
            try GatewayWire.decodeRecord(caRecord(TestCertificates.valid))
                == .caCertificate(TestCertificates.valid))
        // The body may come before the type, as JSON allows.
        let reordered = Array(#"{"body":{"counters":[]},"type":"drop-counters","version":1}"#.utf8)
        #expect(try GatewayWire.decodeRecord(reordered) == .dropCounters([]))
    }

    @Test func theDecoderRefusesWhatGoRefuses() {
        let conn = connectionBody
        let cases: [(String, [UInt8], GatewayWireError.Kind)] = [
            ("unknown type", recordJSON("bogus", "{}"), .unknownType),
            ("control type", recordJSON("stop", "{}"), .wrongChannel),
            ("control type start", recordJSON("start", "{}"), .wrongChannel),
            (
                "version 2",
                Array(#"{"version":2,"type":"drop-counters","body":{"counters":[]}}"#.utf8),
                .invalid
            ),
            (
                "no version", Array(#"{"type":"drop-counters","body":{"counters":[]}}"#.utf8),
                .schema
            ),
            ("no body", Array(#"{"version":1,"type":"drop-counters"}"#.utf8), .schema),
            (
                "unknown envelope field",
                Array(#"{"version":1,"type":"drop-counters","body":{"counters":[]},"x":1}"#.utf8),
                .schema
            ),
            (
                "unknown body field", recordJSON("drop-counters", #"{"counters":[],"extra":1}"#),
                .schema
            ),
            (
                "unknown field, other case", recordJSON("drop-counters", #"{"Counters":[]}"#),
                .schema
            ),
            (
                "duplicate key", recordJSON("drop-counters", #"{"counters":[],"counters":[]}"#),
                .schema
            ),
            ("null body", recordJSON("drop-counters", "null"), .schema),
            ("null field", recordJSON("drop-counters", #"{"counters":null}"#), .schema),
            (
                "wrong type",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""id":1"#, with: #""id":"1""#)),
                .schema
            ),
            (
                "fraction",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""id":1"#, with: #""id":1.5"#)),
                .schema
            ),
            (
                "exponent",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""id":1"#, with: #""id":1e2"#)),
                .schema
            ),
            (
                "negative count",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(of: #""bytesUp":10"#, with: #""bytesUp":-1"#)),
                .schema
            ),
            (
                "minus zero count",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(of: #""bytesUp":10"#, with: #""bytesUp":-0"#)),
                .schema
            ),
            (
                "count out of range",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(
                        of: #""bytesUp":10"#, with: #""bytesUp":18446744073709551616"#)), .schema
            ),
            (
                "count over 2^53",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(
                        of: #""bytesUp":10"#, with: #""bytesUp":9007199254740992"#)), .invalid
            ),
            (
                "missing field",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""status":"completed","#, with: "")
                ), .schema
            ),
            (
                "trailing data",
                recordJSON("drop-counters", #"{"counters":[]}"#) + Array(" {}".utf8), .schema
            ),
            (
                "invalid UTF-8",
                recordJSON(
                    "alert", alertBody.replacingOccurrences(of: "evil.example", with: "evil")
                ).map { $0 == 0x76 ? 0xFF : $0 }, .schema
            ),
            (
                "lone surrogate",
                recordJSON(
                    "alert",
                    alertBody.replacingOccurrences(of: "outside its rule", with: #"\ud800"#)),
                .schema
            ),
            (
                "raw control character",
                recordJSON(
                    "alert",
                    alertBody.replacingOccurrences(of: "outside its rule", with: "a\u{01}b")),
                .schema
            ),
            (
                "too deep", recordJSON("drop-counters", #"{"counters":[[[[[[[[[[[]]]]]]]]]]]}"#),
                .schema
            ),
            ("not JSON", Array("{".utf8), .schema),
            (
                "zero id",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""id":1"#, with: #""id":0"#)),
                .invalid
            ),
            (
                "bad protocol",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""https""#, with: #""quic""#)),
                .invalid
            ),
            (
                "localhost name",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(
                        of: #""name":"api.anthropic.com""#, with: #""name":"localhost""#)), .invalid
            ),
            (
                "numeric last label",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(
                        of: #""name":"api.anthropic.com""#, with: #""name":"a.0x1f""#)), .invalid
            ),
            (
                "pattern as host",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(
                        of: #""name":"api.anthropic.com""#, with: #""name":"*.example.com""#)),
                .invalid
            ),
            (
                "address not canonical",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(of: "198.18.0.5", with: "::FFFF:198.18.0.5")),
                .invalid
            ),
            (
                "address with zone",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: "198.18.0.5", with: "fe80::1%en0")),
                .invalid
            ),
            (
                "port too high",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(of: #""port":443"#, with: #""port":65536"#)), .invalid
            ),
            (
                "end before start",
                recordJSON(
                    "connection",
                    conn.replacingOccurrences(of: "1764633601000000", with: "1764633599000000")),
                .invalid
            ),
            (
                "alpn control character",
                recordJSON(
                    "connection", conn.replacingOccurrences(of: #""h2""#, with: #""h\u0002""#)),
                .invalid
            ),
            (
                "blocked without reason",
                recordJSON(
                    "exchange",
                    exchangeBody.replacingOccurrences(
                        of: #","reason":"address not allowed""#, with: "")), .invalid
            ),
            (
                "status 99",
                recordJSON(
                    "exchange",
                    exchangeBody.replacingOccurrences(
                        of: #""path":"/""#, with: #""path":"/","status":99"#)), .invalid
            ),
            (
                "lower-case method",
                recordJSON(
                    "exchange", exchangeBody.replacingOccurrences(of: #""GET""#, with: #""get""#)),
                .invalid
            ),
            (
                "path with space",
                recordJSON(
                    "exchange",
                    exchangeBody.replacingOccurrences(of: #""path":"/""#, with: #""path":"/a b""#)),
                .invalid
            ),
            (
                "unknown alert kind",
                recordJSON(
                    "alert", alertBody.replacingOccurrences(of: "placeholder-misuse", with: "other")
                ), .invalid
            ),
            (
                "duplicate drop kind",
                recordJSON(
                    "drop-counters",
                    #"{"counters":[{"kind":"a","packets":1},{"kind":"a","packets":1}]}"#), .invalid
            ),
            (
                "drop counter without packets",
                recordJSON("drop-counters", #"{"counters":[{"kind":"a"}]}"#), .schema
            ),
            (
                "too many drop counters",
                recordJSON(
                    "drop-counters",
                    "{\"counters\":["
                        + (0...64).map { "{\"kind\":\"k\($0)\",\"packets\":1}" }.joined(
                            separator: ",") + "]}"), .invalid
            ),
            ("certificate with text after", caRecord(TestCertificates.valid + "x"), .invalid),
            (
                "certificate with CRLF",
                caRecord(TestCertificates.valid.replacingOccurrences(of: "\n", with: "\r\n")),
                .invalid
            ),
            (
                "certificate with a header",
                caRecord(
                    TestCertificates.valid.replacingOccurrences(
                        of: "-----\nMIIB", with: "-----\nProc-Type: 4\n\nMIIB")), .invalid
            ),
            (
                "two certificates", caRecord(TestCertificates.valid + TestCertificates.valid),
                .invalid
            ),
            ("certificate not a CA", caRecord(TestCertificates.notCA), .invalid),
            ("certificate for P-384", caRecord(TestCertificates.p384), .invalid),
            ("certificate empty", caRecord(""), .invalid),
            (
                "certificate too long",
                caRecord(String(repeating: "A", count: GatewayWire.maxCertificateBytes + 1)),
                .invalid
            ),
        ]
        for (name, payload, kind) in cases {
            let error = refusal(payload)
            #expect(error?.kind == kind, "\(name)")
        }
    }

    @Test func theCommonNameMustNameTheRun() throws {
        try GatewayWire.checkCommonName(ofCertificate: TestCertificates.valid, runID: "run-test-1")
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.checkCommonName(
                ofCertificate: TestCertificates.valid, runID: "run-test-2")
        }
    }

    @Test func errorsNeverQuoteTheValue() {
        let payloads = [
            recordJSON(
                "alert",
                alertBody.replacingOccurrences(of: "evil.example", with: "\(secretMarker).bad host")
            ),
            recordJSON("drop-counters", "{\"\(secretMarker)\":1}"),
            recordJSON(
                "connection",
                connectionBody.replacingOccurrences(of: "h2", with: "\(secretMarker)\\u0001")),
            recordJSON(secretMarker.lowercased(), "{}"),
            caRecord(secretMarker),
        ]
        for payload in payloads {
            let error = refusal(payload)
            #expect(error != nil)
            #expect(
                !"\(String(describing: error))".lowercased().contains(secretMarker.lowercased()))
        }
    }

    @Test func checksMirrorLimitsGo() {
        #expect(Check.isHostPattern("*.npmjs.org"))
        #expect(!Check.isHostPattern("*.localhost"))
        #expect(!Check.isHostPattern("a..b"))
        #expect(!Check.isHostPattern("-a.com"))
        #expect(!Check.isHostPattern("1.2.3.4"))
        #expect(Check.isHostPattern("a.0x1g"))
        #expect(Check.isPathPattern("/"))
        #expect(Check.isPathPattern("/v1/*/count"))
        #expect(Check.isPathPattern("/v2/**"))
        #expect(!Check.isPathPattern("/a//b"))
        #expect(!Check.isPathPattern("/a*b"))
        #expect(Check.isMaskedCIDR("fd00::/8"))
        #expect(!Check.isMaskedCIDR("10.0.0.1/8"))
        #expect(!Check.isMaskedCIDR("10.0.0.0/33"))
        #expect(!Check.isMaskedCIDR("10.0.0.0/08"))
        #expect(IPText.canonical("2001:0db8:0:0:0:0:0:1") == "2001:db8::1")
        #expect(IPText.canonical("::ffff:1.2.3.4") == "::ffff:1.2.3.4")
        #expect(IPText.canonical("1:0:0:1:0:0:0:1") == "1:0:0:1::1")
        #expect(IPText.canonical("example.com") == nil)
    }

    // MARK: Rate limit

    @Test func thePacerWaitsOnlyPastTheBurst() {
        let pacer = RecordPacer(
            framesPerSecond: 10, frameBurst: 2, bytesPerSecond: 1e9, byteBurst: 1e9)
        #expect(pacer.reserve(bytes: 10) == .zero)
        #expect(pacer.reserve(bytes: 10) == .zero)
        let wait = pacer.reserve(bytes: 10)
        #expect(wait > .milliseconds(50) && wait <= .milliseconds(100))
        let bytes = RecordPacer(
            framesPerSecond: 1e9, frameBurst: 1e9, bytesPerSecond: 1000, byteBurst: 1000)
        #expect(bytes.reserve(bytes: 1000) == .zero)
        #expect(bytes.reserve(bytes: 500) > .milliseconds(400))
    }
}

// `set-credential`, for av-injector only.
extension GatewayWireTests {
    @Test func theSetCredentialFrameHasTheExactFormAndCarriesTheSecretOnlyInTheFrame() throws {
        let secret = try Secret(text: secretMarker)
        let message = GatewayControl.setCredential(slot: "anthropic", secret: secret)
        let frame = try GatewayWire.frame(message)
        #expect(
            text(frame)
                == #"{"version":1,"type":"set-credential","body":{"slot":"anthropic","secret":"\#(secretMarker)"}}"#
        )
        let payload = Array(text(frame).utf8)
        #expect(frame.bytes == (try GatewayWire.frame(payload: payload)))
        // Nothing that prints shows the secret.
        for printed in ["\(frame)", "\(message)", String(reflecting: message)] {
            #expect(!printed.contains(secretMarker))
        }
        // It is a control message, never a record.
        #expect(throws: GatewayWireError.self) { try GatewayWire.decodeRecord(payload) }
    }

    /// Security: a sent frame is zeroed by `wipe`, so no copy of the token stays in memory.
    @Test func aWipedFrameHoldsOnlyZeros() throws {
        let frame = try GatewayWire.frame(
            .setCredential(slot: "anthropic", secret: try Secret(text: secretMarker)))
        #expect(text(frame).contains(secretMarker))
        frame.wipe()
        #expect(frame.bytes.allSatisfy { $0 == 0 })
        #expect(frame.count > 4)
    }

    /// Security: a slot out of form is refused before a frame exists, and the error never
    /// names the secret.
    @Test func aSetCredentialOutsideTheLimitsIsNotSent() throws {
        let secret = try Secret(text: secretMarker)
        for slot in ["", "Upper", "a b", String(repeating: "a", count: 300)] {
            do {
                _ = try GatewayWire.frame(.setCredential(slot: slot, secret: secret))
                Issue.record("sent slot \(slot)")
            } catch {
                #expect(error.kind == .invalid)
                #expect(!"\(error)".contains(secretMarker))
            }
        }
    }
}
