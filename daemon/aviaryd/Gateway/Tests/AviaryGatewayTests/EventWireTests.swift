import Foundation
import Testing

@testable import AviaryGateway

/// The Swift decoder of the `event` and `capture` records and of `captureKey` must refuse every
/// message the Go decoder refuses (`gateway/internal/wire/event_test.go`). Each refusal is also
/// checked against a good control, and must not be `unknownType`, so a missing decoder cannot make
/// these tests pass.
@Suite struct EventWireTests {
    static func ev(_ extra: String = "") -> String {
        #"{"ts":1,"kind":"user","origin":"request","status":"ok","summary":"hi""# + extra + "}"
    }

    static func cap(_ data: String) -> String {
        #"{"version":2,"exchange":1,"part":"request-body","seq":0,"data":"# + data
            + #","last":false,"cut":false}"#
    }

    static func b64(_ count: Int) -> String {
        "\"" + Data(repeating: 0xFF, count: count).base64EncodedString() + "\""
    }

    static func entries(_ n: Int) -> String {
        (0..<n).map { "\"k\($0)\":\"v\"" }.joined(separator: ",")
    }

    static let exchange =
        #"{"id":1,"connectionId":1,"ts":1,"method":"GET","host":"a.example","path":"/","bytesUp":0,"bytesDown":0,"decision":"allowed""#

    private func refusal(_ type: String, _ body: [UInt8]) -> GatewayWireError? {
        let payload =
            Array("{\"version\":1,\"type\":\"\(type)\",\"body\":".utf8) + body + Array("}".utf8)
        do {
            _ = try GatewayWire.decodeRecord(payload)
            return nil
        } catch {
            return error
        }
    }

    private func refusal(_ type: String, _ body: String) -> GatewayWireError? {
        refusal(type, Array(body.utf8))
    }

    /// The reader of a run refuses a type its helper may not send, and that ends the run.
    @Test func onlyTheProxyMaySendEventsAndCaptures() {
        #expect(GatewayHelper.proxy.recordTypes.contains("event"))
        #expect(GatewayHelper.proxy.recordTypes.contains("capture"))
        for helper in [GatewayHelper.netstack, .injector] {
            #expect(!helper.recordTypes.contains("event"))
            #expect(!helper.recordTypes.contains("capture"))
        }
    }

    @Test func goodEventsAndCapturesDecode() throws {
        let cases: [(String, String)] = [
            ("event", Self.ev()),
            ("event", Self.ev(#","attrs":{"a":"x","b":0,"c":9223372036854775807}"#)),
            ("event", Self.ev(#","attrs":{}"#)),
            ("event", Self.ev(#","toolUseId":"toolu_01A","textCut":true,"text":"line\nbreak""#)),
            ("capture", Self.cap(Self.b64(Self.maxChunk))),
            ("capture", Self.cap(#""AP8=""#)),
            (
                "capture",
                Self.cap(#""""#).replacingOccurrences(
                    of: "\"last\":false",
                    with: "\"last\":true,\"size\":0,\"sha384\":\"\(Self.emptySHA)\"")
            ),
            (
                "capture",
                Self.cap(#""eA==""#).replacingOccurrences(
                    of: "\"seq\":0", with: "\"seq\":9007199254740991"
                ).replacingOccurrences(
                    of: "\"last\":false",
                    with: "\"last\":true,\"size\":1099511627776,\"sha384\":\"\(Self.xSHA)\"")
            ),
            ("exchange", Self.exchange + #","captureKey":5}"#),
        ]
        for (type, body) in cases {
            #expect(refusal(type, body) == nil, "\(type): \(body.prefix(80))")
        }
    }

    static let maxChunk = GatewayWire.maxCaptureChunkBytes
    static let xSHA =
        "d752c2c51fba0e29aa190570a9d4253e44077a058d3297fa3a5630d5bd012622f97c28acaed313b5c83bb990caa7da85"
    static let emptySHA =
        "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da274edebfe76f65fbd51ad2f14898b95b"

    @Test func aDecodedEventKeepsItsFields() throws {
        let payload = Array(
            "{\"version\":1,\"type\":\"event\",\"body\":\(Self.ev(#","toolUseId":"t1","attrs":{"s":"1","n":1},"text":"body","textCut":true"#))}"
                .utf8)
        guard case .event(let e) = try GatewayWire.decodeRecord(payload) else {
            Issue.record("not an event")
            return
        }
        #expect(e.attrs == ["s": .string("1"), "n": .int(1)])
        #expect(e.toolUseId == "t1" && e.text == "body" && e.textCut && e.summary == "hi")
        let chunk = Array(
            "{\"version\":1,\"type\":\"capture\",\"body\":\(Self.cap(#""AP8=""#))}".utf8)
        guard case .capture(let c) = try GatewayWire.decodeRecord(chunk) else {
            Issue.record("not a capture")
            return
        }
        #expect(c.data == [0x00, 0xFF] && c.exchange == 1 && c.part == "request-body")
        let ex = Array(
            "{\"version\":1,\"type\":\"exchange\",\"body\":\(Self.exchange),\"captureKey\":9}}".utf8
        )
        guard case .exchange(let x) = try GatewayWire.decodeRecord(ex) else {
            Issue.record("not an exchange")
            return
        }
        #expect(x.captureKey == 9)
    }

    @Test func everyEventRefusalOfTheGoDecoderIsRefused() {
        let tooLongText =
            #","text":""# + String(repeating: "a", count: GatewayWire.maxEventTextBytes + 1) + "\""
        let cases: [String: String] = [
            "unknown field": Self.ev(#","extra":1"#),
            "duplicate key": Self.ev(#","ts":2"#),
            "missing summary": #"{"ts":1,"kind":"user","origin":"request","status":"ok"}"#,
            "kind unknown": Self.ev().replacingOccurrences(of: "\"user\"", with: "\"note\""),
            "kind net": Self.ev().replacingOccurrences(of: "\"user\"", with: "\"net\""),
            "origin unknown": Self.ev().replacingOccurrences(of: "\"request\"", with: "\"both\""),
            "status unknown": Self.ev().replacingOccurrences(of: "\"ok\"", with: "\"done\""),
            "status blocked": Self.ev().replacingOccurrences(of: "\"ok\"", with: "\"blocked\""),
            "ts string": Self.ev().replacingOccurrences(of: "\"ts\":1", with: "\"ts\":\"1\""),
            "ts zero": Self.ev().replacingOccurrences(of: "\"ts\":1", with: "\"ts\":0"),
            "ts negative zero": Self.ev().replacingOccurrences(of: "\"ts\":1", with: "\"ts\":-0"),
            "ts above 2^53": Self.ev().replacingOccurrences(
                of: "\"ts\":1", with: "\"ts\":9007199254740992"),
            "summary empty": Self.ev().replacingOccurrences(of: "\"hi\"", with: "\"\""),
            "summary control escape": Self.ev().replacingOccurrences(
                of: "\"hi\"", with: #""a\u0000b""#),
            "summary newline": Self.ev().replacingOccurrences(of: "\"hi\"", with: #""a\nb""#),
            "summary delete": Self.ev().replacingOccurrences(of: "\"hi\"", with: #""a\u007fb""#),
            "summary C1": Self.ev().replacingOccurrences(of: "\"hi\"", with: #""a\u0085b""#),
            "summary U+2028": Self.ev().replacingOccurrences(of: "\"hi\"", with: #""a b""#),
            "summary U+2029": Self.ev().replacingOccurrences(of: "\"hi\"", with: #""a b""#),
            "summary 201 characters": Self.ev().replacingOccurrences(
                of: "\"hi\"", with: "\"" + String(repeating: "é", count: 201) + "\""),
            "text one byte over": Self.ev(tooLongText),
            "text null": Self.ev(#","text":null"#),
            "text number": Self.ev(#","text":1"#),
            "textCut number": Self.ev(#","textCut":1"#),
            "textCut null": Self.ev(#","textCut":null"#),
            "toolUseId control": Self.ev(#","toolUseId":"a\u0001""#),
            "toolUseId non-ASCII": Self.ev(#","toolUseId":"é""#),
            "toolUseId 129 bytes": Self.ev(
                #","toolUseId":""# + String(repeating: "a", count: 129) + "\""),
            "attrs value negative": Self.ev(#","attrs":{"a":-1}"#),
            "attrs value negative zero": Self.ev(#","attrs":{"a":-0}"#),
            "attrs value fraction": Self.ev(#","attrs":{"a":1.5}"#),
            "attrs value exponent": Self.ev(#","attrs":{"a":1e3}"#),
            "attrs value over int64": Self.ev(#","attrs":{"a":9223372036854775808}"#),
            "attrs value object": Self.ev(#","attrs":{"a":{"b":1}}"#),
            "attrs value array": Self.ev(#","attrs":{"a":[1]}"#),
            "attrs value null": Self.ev(#","attrs":{"a":null}"#),
            "attrs value bool": Self.ev(#","attrs":{"a":true}"#),
            "attrs value 1025 bytes": Self.ev(
                #","attrs":{"a":""# + String(repeating: "a", count: 1025) + "\"}"),
            "attrs key bad": Self.ev(#","attrs":{"a b":"v"}"#),
            "attrs key hyphen": Self.ev(#","attrs":{"a-b":"v"}"#),
            "attrs key empty": Self.ev(#","attrs":{"":"v"}"#),
            "attrs key 65 bytes": Self.ev(
                #","attrs":{""# + String(repeating: "a", count: 65) + #"":"v"}"#),
            "attrs duplicate key same": Self.ev(#","attrs":{"a":"x","a":"y"}"#),
            "attrs duplicate key mixed": Self.ev(#","attrs":{"a":"x","a":1}"#),
            "attrs array": Self.ev(#","attrs":[]"#),
            "attrs null": Self.ev(#","attrs":null"#),
            "attrs 33 entries": Self.ev(#","attrs":{"# + Self.entries(33) + "}"),
        ]
        for (name, body) in cases.sorted(by: { $0.key < $1.key }) {
            let error = refusal("event", body)
            #expect(error != nil, "\(name) was accepted")
            #expect(error?.kind != .unknownType, "\(name): the type is not known")
        }
        #expect(refusal("event", Self.ev(#","attrs":{"# + Self.entries(32) + "}")) == nil)
    }

    @Test func anEventWithInvalidUTF8IsRefused() {
        let head = Array(
            #"{"ts":1,"kind":"user","origin":"request","status":"ok","summary":"a"#.utf8)
        let tail = Array(#"b"}"#.utf8)
        #expect(refusal("event", head + [0xFF] + tail) != nil)
        let text = Array(
            #"{"ts":1,"kind":"user","origin":"request","status":"ok","summary":"hi","text":"a"#.utf8
        )
        #expect(refusal("event", text + [0xC3] + Array(#""}"#.utf8)) != nil)
    }

    @Test func everyCaptureRefusalOfTheGoDecoderIsRefused() {
        let good = Self.cap(#""eA==""#)
        let cases: [String: String] = [
            "unknown field": good.replacingOccurrences(of: "\"cut\"", with: "\"x\":1,\"cut\""),
            "duplicate key": good.replacingOccurrences(
                of: "\"seq\":0", with: "\"seq\":0,\"seq\":1"),
            "exchange 0": good.replacingOccurrences(of: "\"exchange\":1", with: "\"exchange\":0"),
            "exchange negative": good.replacingOccurrences(
                of: "\"exchange\":1", with: "\"exchange\":-1"),
            "exchange negative zero": good.replacingOccurrences(
                of: "\"exchange\":1", with: "\"exchange\":-0"),
            "exchange 2^53": good.replacingOccurrences(
                of: "\"exchange\":1", with: "\"exchange\":9007199254740992"),
            "part unknown": good.replacingOccurrences(of: "request-body", with: "trailers"),
            "seq 2^53": good.replacingOccurrences(
                of: "\"seq\":0", with: "\"seq\":9007199254740992"),
            "version 1": good.replacingOccurrences(of: "\"version\":2", with: "\"version\":1"),
            "version missing": good.replacingOccurrences(of: "\"version\":2,", with: ""),
            "old form":
                #"{"exchange":1,"part":"request-body","seq":0,"data":"eA==","last":false,"cut":false}"#,
            "last no size": good.replacingOccurrences(
                of: "\"last\":false", with: "\"last\":true,\"sha384\":\"\(Self.xSHA)\""),
            "last no digest": good.replacingOccurrences(
                of: "\"last\":false", with: "\"last\":true,\"size\":1"),
            "digest upper case": good.replacingOccurrences(
                of: "\"last\":false",
                with: "\"last\":true,\"size\":1,\"sha384\":\"\(Self.xSHA.uppercased())\""),
            "digest short": good.replacingOccurrences(
                of: "\"last\":false",
                with: "\"last\":true,\"size\":1,\"sha384\":\"\(Self.xSHA.dropLast())\""),
            "digest not last": good.replacingOccurrences(
                of: "\"cut\":false", with: "\"cut\":false,\"sha384\":\"\(Self.xSHA)\""),
            "size not last": good.replacingOccurrences(
                of: "\"cut\":false", with: "\"cut\":false,\"size\":1"),
            "size under the chunk": good.replacingOccurrences(
                of: "\"last\":false",
                with: "\"last\":true,\"size\":0,\"sha384\":\"\(Self.xSHA)\""),
            "size negative": good.replacingOccurrences(
                of: "\"last\":false",
                with: "\"last\":true,\"size\":-1,\"sha384\":\"\(Self.xSHA)\""),
            "size 2^53": good.replacingOccurrences(
                of: "\"last\":false",
                with: "\"last\":true,\"size\":9007199254740992,\"sha384\":\"\(Self.xSHA)\""),
            "seq negative": good.replacingOccurrences(of: "\"seq\":0", with: "\"seq\":-1"),
            "data not base64": Self.cap(#""!!!!""#),
            "data url alphabet": Self.cap(#""_-__""#),
            "data no padding": Self.cap(#""eA""#),
            "data stray bits": Self.cap(#""eB==""#),
            "data with newline": Self.cap(#""eA\n==""#),
            "data with space": Self.cap(#""eA ==""#),
            "data padding in the middle": Self.cap(#""eA==eA==""#),
            "data a number": Self.cap("1"),
            "data an array": Self.cap("[1]"),
            "data null": Self.cap("null"),
            "data one byte over": Self.cap(Self.b64(Self.maxChunk + 1)),
            "empty not last": Self.cap(#""""#),
            "missing last":
                #"{"exchange":1,"part":"request-body","seq":0,"data":"eA==","cut":false}"#,
            "missing cut":
                #"{"exchange":1,"part":"request-body","seq":0,"data":"eA==","last":false}"#,
            "last as number": good.replacingOccurrences(of: "\"last\":false", with: "\"last\":0"),
            "cut as string": good.replacingOccurrences(of: "\"cut\":false", with: "\"cut\":\"no\""),
        ]
        for (name, body) in cases.sorted(by: { $0.key < $1.key }) {
            let error = refusal("capture", body)
            #expect(error != nil, "\(name) was accepted")
            #expect(error?.kind != .unknownType, "\(name): the type is not known")
        }
    }

    @Test func aBadCaptureKeyOnAnExchangeIsRefused() {
        for key in ["-1", "-0", "9007199254740992", "1.5", "null", "\"1\""] {
            let error = refusal("exchange", Self.exchange + #","captureKey":"# + key + "}")
            #expect(error != nil, "captureKey \(key) was accepted")
        }
    }
}
