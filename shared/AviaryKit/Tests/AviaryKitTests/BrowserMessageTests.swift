import Foundation
import Testing

@testable import AviaryKit

/// The browser channel's messages. `samples` holds the bytes of
/// `guest/linux/internal/proto/browser_test.go`, byte for byte: the guest ones are decoded here,
/// the host ones encoded.
@Suite struct BrowserMessageTests {
    static let samples: [String: String] = [
        "tabs": """
        00000108017b226167656e74546172676574223a2241314232222c2274616273223a5b7b22696422\
        3a2241314232222c226c6f6164696e67223a66616c73652c226f70656e65724964223a22222c2274\
        69746c65223a2269526176656e205c22686f6d655c22222c2275726c223a2268747470733a2f2f69\
        726176656e2e696f2f227d2c7b226964223a2243334434222c226c6f6164696e67223a747275652c\
        226f70656e65724964223a2241314232222c227469746c65223a225369676e20696e222c2275726c\
        223a2268747470733a2f2f6578616d706c652e636f6d2f6c6f67696e227d5d2c2274797065223a22\
        62726f7773657254616273222c22766965776564223a2243334434227d
        """,
        "frame": """
        00000049017b22686569676874223a3830302c22736571223a372c22746172676574223a22413142\
        32222c2274797065223a2262726f777365724672616d65222c227769647468223a313238307d0000\
        001702ffd8ffc00011080320050003012200021101031101ffd9
        """,
        "focus": """
        0000006e017b226175746f636f6d706c657465223a2263757272656e742d70617373776f7264222c\
        22686f7374223a226578616d706c652e636f6d222c226b696e64223a22736563726574222c227461\
        72676574223a2243334434222c2274797065223a2262726f77736572466f637573227d
        """,
        "dialog": """
        0000007a017b2264656661756c7450726f6d7074223a22726176656e222c226469616c6f67547970\
        65223a2270726f6d7074222c226964223a226431222c226d657373616765223a224e616d653f5c6e\
        506c65617365222c22746172676574223a2241314232222c2274797065223a2262726f7773657244\
        69616c6f67227d
        """,
        "downloads": """
        00000074017b226974656d73223a5b7b226279746573223a3531322c226964223a22672d31222c22\
        6e616d65223a227265706f72742e706466222c227374617465223a22696e50726f6772657373222c\
        22746f74616c223a313032347d5d2c2274797065223a2262726f77736572446f776e6c6f61647322\
        7d
        """,
        "event": """
        00000077017b226163746f72223a226167656e74222c2264657461696c223a22222c226d6574686f\
        64223a22506167652e6e61766967617465222c22746172676574223a2241314232222c2274797065\
        223a2262726f777365724576656e74222c2275726c223a2268747470733a2f2f69726176656e2e69\
        6f2f227d
        """,
        "console": """
        00000095017b226c6576656c223a227761726e696e67222c226c696e65223a34322c227461726765\
        74223a2241314232222c2274657874223a224661696c656420746f206c6f61645c6ec3a9222c2274\
        73223a313736353030303030303132332c2274797065223a2262726f77736572436f6e736f6c6522\
        2c2275726c223a2268747470733a2f2f69726176656e2e696f2f6170702e6a73227d
        """,
        "watch": """
        00000047017b226d6178486569676874223a3830302c226d61785769647468223a313238302c2274\
        6172676574223a2241314232222c2274797065223a2262726f777365725761746368227d
        """,
        "mouse": """
        00000088017b22627574746f6e223a226c656674222c22636c69636b436f756e74223a312c226576\
        656e74223a226d6f75736550726573736564222c226b696e64223a226d6f757365222c226d6f6469\
        6669657273223a302c22746172676574223a2241314232222c2274797065223a2262726f77736572\
        496e707574222c2278223a31302c2279223a32307d
        """,
        "wheel": """
        0000006b017b2264656c746158223a302c2264656c746159223a2d3132302c226b696e64223a2277\
        6865656c222c226d6f64696669657273223a382c22746172676574223a2241314232222c22747970\
        65223a2262726f77736572496e707574222c2278223a31302c2279223a32307d
        """,
        "key": """
        0000008a017b22636f6465223a22456e746572222c226576656e74223a226b6579446f776e222c22\
        6b6579223a22456e746572222c226b6579436f6465223a31332c226b696e64223a226b6579222c22\
        6d6f64696669657273223a302c22746172676574223a2241314232222c2274657874223a225c7222\
        2c2274797065223a2262726f77736572496e707574227d
        """,
        "text": """
        00000045017b226b696e64223a2274657874222c22746172676574223a2241314232222c22746578\
        74223a2268c3a96c6c6f222c2274797065223a2262726f77736572496e707574227d
        """,
        "action": """
        00000065017b22646f776e6c6f61644964223a22222c226b696e64223a226e61766967617465222c\
        22746172676574223a2241314232222c2274797065223a2262726f77736572416374696f6e222c22\
        75726c223a2268747470733a2f2f69726176656e2e696f2f227d
        """,
        "answer": """
        0000004b017b22616363657074223a747275652c226964223a226431222c2270726f6d7074546578\
        74223a22726176656e222c2274797065223a2262726f777365724469616c6f67416e73776572227d
        """,
        "lock": """
        0000002c017b2265706f6368223a332c2268656c64223a747275652c2274797065223a2262726f77\
        7365724c6f636b227d
        """,
        "lockState": """
        00000048017b2265706f6368223a332c2268656c64223a66616c73652c22726561736f6e223a2268\
        6f7374207175696574222c2274797065223a2262726f777365724c6f636b5374617465227d
        """,
        "profile": """
        00000029017b22616374696f6e223a2273617665222c2274797065223a2262726f7773657250726f\
        66696c65227d
        """,
        "chooser": """
        0000005f017b22616363657074223a22696d6167652f2a2c2e706466222c226964223a226631222c\
        226d756c7469706c65223a747275652c22746172676574223a2241314232222c2274797065223a22\
        62726f7773657246696c6543686f6f736572227d
        """,
        "auth": """
        00000078017b22686f7374223a22696e7472616e65742e6578616d706c652e636f6d222c22696422\
        3a226131222c227265616c6d223a225374616666205c226f6e6c795c22222c22736368656d65223a\
        226261736963222c22746172676574223a2241314232222c2274797065223a2262726f7773657241\
        757468227d
        """,
        "selection": """
        00000046017b22746172676574223a2241314232222c2274657874223a226c696e65206f6e655c6e\
        6c696e6520c3a9222c2274797065223a2262726f7773657253656c656374696f6e227d
        """,
        "chooserAnswer": """
        00000074017b2263616e63656c223a66616c73652c226964223a226631222c227061746873223a5b\
        222f686f6d652f6167656e742f446f776e6c6f6164732f612e706466222c222f776f726b2f622063\
        2e706e67225d2c2274797065223a2262726f7773657246696c6543686f6f736572416e7377657222\
        7d
        """,
        "chooserCancel": """
        00000046017b2263616e63656c223a747275652c226964223a226631222c227061746873223a5b5d\
        2c2274797065223a2262726f7773657246696c6543686f6f736572416e73776572227d
        """,
        "authAnswer": """
        0000005b017b2263616e63656c223a66616c73652c226964223a226131222c2270617373776f7264\
        223a227851332d7052372e6b222c2274797065223a2262726f7773657241757468416e7377657222\
        2c2275736572223a22726176656e227d
        """,
        "copy": """
        00000058017b22646f776e6c6f61644964223a22222c226b696e64223a22636f707953656c656374\
        696f6e222c22746172676574223a2241314232222c2274797065223a2262726f7773657241637469\
        6f6e222c2275726c223a22227d
        """,
    ]

    /// The smallest JPEG shape the check takes: SOI, a SOF0 of 1280 x 800, EOI.
    static let body = jpeg(sof: 0xC0, width: 1280, height: 800)

    static func jpeg(sof marker: UInt8, width: Int, height: Int) -> [UInt8] {
        [
            0xFF, 0xD8, 0xFF, marker, 0x00, 0x11, 0x08,
            UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF),
            0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0xFF, 0xD9,
        ]
    }

    static func bytes(_ name: String) -> [UInt8] {
        let hex = Array(samples[name]!.utf8)
        var out: [UInt8] = []
        var index = 0
        while index < hex.count {
            out.append(UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16)!)
            index += 2
        }
        return out
    }

    static let guestSamples: [(String, GuestBrowserMessage)] = [
        (
            "tabs",
            .tabs(
                BrowserTabs(
                    tabs: [
                        BrowserTab(
                            id: "A1B2", title: "iRaven \"home\"", url: "https://iraven.io/",
                            loading: false),
                        BrowserTab(
                            id: "C3D4", title: "Sign in", url: "https://example.com/login",
                            loading: true,
                            openerId: "A1B2"),
                    ], agentTarget: "A1B2", viewed: "C3D4"))
        ),
        (
            "frame",
            .frame(BrowserPicture(target: "A1B2", seq: 7, width: 1280, height: 800, body: body))
        ),
        (
            "focus",
            .focus(
                BrowserFocus(
                    target: "C3D4", kind: .secret, autocomplete: "current-password",
                    host: "example.com"))
        ),
        (
            "dialog",
            .dialog(
                BrowserDialog(
                    target: "A1B2", id: "d1", dialogType: .prompt, message: "Name?\nPlease",
                    defaultPrompt: "raven"))
        ),
        (
            "downloads",
            .downloads([
                BrowserDownload(
                    id: "g-1", name: "report.pdf", bytes: 512, total: 1024, state: .inProgress)
            ])
        ),
        (
            "event",
            .event(
                BrowserEventMessage(
                    actor: .agent, method: "Page.navigate", target: "A1B2",
                    url: "https://iraven.io/", detail: ""))
        ),
        (
            "console",
            .console(
                BrowserConsoleMessage(
                    target: "A1B2", level: .warning, text: "Failed to load\n\u{e9}",
                    url: "https://iraven.io/app.js", line: 42, ts: 1_765_000_000_123))
        ),
        (
            "chooser",
            .fileChooser(
                BrowserFileChooser(target: "A1B2", id: "f1", multiple: true, accept: "image/*,.pdf")
            )
        ),
        (
            "auth",
            .auth(
                BrowserAuthRequest(
                    target: "A1B2", id: "a1", host: "intranet.example.com",
                    realm: "Staff \"only\"", scheme: "basic"))
        ),
        ("selection", .selection(BrowserSelection(target: "A1B2", text: "line one\nline \u{e9}"))),
        ("lockState", .lockState(BrowserLockState(held: false, epoch: 3, reason: .hostQuiet))),
    ]

    static var hostSamples: [(String, HostBrowserMessage)] {
        var mouse = BrowserInput(target: "A1B2", kind: .mouse)
        (mouse.event, mouse.x, mouse.y, mouse.button, mouse.clickCount) = (
            "mousePressed", 10, 20, "left", 1
        )
        var wheel = BrowserInput(target: "A1B2", kind: .wheel)
        (wheel.x, wheel.y, wheel.deltaY, wheel.modifiers) = (10, 20, -120, 8)
        var key = BrowserInput(target: "A1B2", kind: .key)
        (key.event, key.key, key.code, key.text, key.keyCode) = (
            "keyDown", "Enter", "Enter", "\r", 13
        )
        var text = BrowserInput(target: "A1B2", kind: .text)
        text.text = "h\u{e9}llo"
        return [
            ("watch", .watch(BrowserWatch(target: "A1B2", maxWidth: 1280, maxHeight: 800))),
            ("mouse", .input(mouse)),
            ("wheel", .input(wheel)),
            ("key", .input(key)),
            ("text", .input(text)),
            (
                "action",
                .action(BrowserAction(kind: .navigate, target: "A1B2", url: "https://iraven.io/"))
            ),
            (
                "answer",
                .dialogAnswer(BrowserDialogAnswer(id: "d1", accept: true, promptText: "raven"))
            ),
            ("lock", .lock(held: true, epoch: 3)),
            ("profile", .profile(.save)),
            (
                "chooserAnswer",
                .fileChooserAnswer(
                    BrowserFileChooserAnswer(
                        id: "f1", cancel: false,
                        paths: ["/home/agent/Downloads/a.pdf", "/work/b c.png"]))
            ),
            ("chooserCancel", .fileChooserAnswer(BrowserFileChooserAnswer(id: "f1", cancel: true))),
            (
                "authAnswer",
                .authAnswer(
                    BrowserAuthAnswer(id: "a1", cancel: false, user: "raven", password: "xQ3-pR7.k")
                )
            ),
            ("copy", .action(BrowserAction(kind: .copySelection, target: "A1B2"))),
        ]
    }

    @Test func everySampleIsCovered() {
        #expect(Self.guestSamples.count + Self.hostSamples.count == Self.samples.count)
    }

    @Test func goSampleBytesDecode() throws {
        for (name, expected) in Self.guestSamples {
            let decoded = try BrowserStreamDecoder.decodeAll(Self.bytes(name))
            #expect(decoded == [expected], "\(name)")
        }
    }

    @Test func hostMessagesEncodeToTheGoBytes() throws {
        for (name, message) in Self.hostSamples {
            #expect(try message.encoded() == Self.bytes(name), "\(name)")
        }
    }

    @Test func aStreamDecodesByteByByte() throws {
        var stream: [UInt8] = []
        for name in ["tabs", "frame", "focus", "frame", "event"] { stream += Self.bytes(name) }
        var decoder = BrowserStreamDecoder()
        var out: [GuestBrowserMessage] = []
        for byte in stream {
            var input = [byte][...]
            while let message = try decoder.next(from: &input) { out.append(message) }
        }
        try decoder.finish()
        #expect(out.count == 5)
        #expect(out[1] == Self.guestSamples[1].1)
    }

    static func bodyHeader(_ length: Int) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
            BrowserFrameType.body,
        ]
    }

    /// The frame sample without its body frame: the JSON frame alone.
    static var frameHeaderOnly: [UInt8] {
        let all = bytes("frame")
        return Array(all.prefix(all.count - body.count - Frame.headerLength))
    }

    /// Security: a picture over 8 MiB is refused from its length alone; exactly 8 MiB passes.
    @Test func aBodyOverEightMebibytesIsRefused() throws {
        var decoder = BrowserStreamDecoder()
        var input = (Self.frameHeaderOnly + Self.bodyHeader(BrowserLimits.bodyBytes + 1))[...]
        #expect(throws: AviaryError.self) { _ = try decoder.next(from: &input) }
        var exact = [UInt8](repeating: 0, count: BrowserLimits.bodyBytes)
        exact.replaceSubrange(0..<Self.body.count, with: Self.body)
        let ok = try BrowserStreamDecoder.decodeAll(
            Self.frameHeaderOnly + Self.bodyHeader(exact.count) + exact)
        guard case .frame(let picture) = ok.first else {
            Issue.record("no picture")
            return
        }
        #expect(picture.body.count == BrowserLimits.bodyBytes)
    }

    /// Security: an unknown message or frame type, a body without its message and a message
    /// without its body close the stream: the next call throws even for a good message.
    @Test func anUnknownTypeClosesTheStream() throws {
        let unknown = try Frame(
            type: BrowserFrameType.json, payload: Array(#"{"type":"browserShell"}"#.utf8)
        ).encoded()
        let cases: [String: [UInt8]] = [
            "unknown message": unknown,
            "host message": Self.bytes("lock"),
            "frame type 3": [0, 0, 0, 1, 0x03, 0x00],
            "body alone": Self.bodyHeader(Self.body.count) + Self.body,
            "frame then json": Self.frameHeaderOnly + Self.bytes("event"),
            "not a jpeg": Self.frameHeaderOnly + Self.bodyHeader(3) + [0x47, 0x49, 0x46],
        ]
        for (name, first) in cases {
            var decoder = BrowserStreamDecoder()
            var input = first[...]
            var failed = false
            do {
                while try decoder.next(from: &input) != nil {}
            } catch {
                failed = true
            }
            #expect(failed, "\(name)")
            var good = Self.bytes("event")[...]
            #expect(throws: AviaryError.self, "\(name)") { _ = try decoder.next(from: &good) }
        }
        var cut = BrowserStreamDecoder()
        var input = Self.frameHeaderOnly[...]
        _ = try cut.next(from: &input)
        #expect(throws: AviaryError.self) { try cut.finish() }
    }

    /// Security: a header with a required member left out is refused, for every guest message.
    @Test func aMissingFieldIsRefused() throws {
        for (name, _) in Self.guestSamples {
            let all = Self.bytes(name)
            let length = Int(all[0]) << 24 | Int(all[1]) << 16 | Int(all[2]) << 8 | Int(all[3])
            let json = Array(all[Frame.headerLength..<Frame.headerLength + length])
            let object = try #require(
                JSONSerialization.jsonObject(with: Data(json)) as? [String: Any])
            for key in object.keys where key != "type" {
                var cut = object
                cut.removeValue(forKey: key)
                let payload = try JSONSerialization.data(
                    withJSONObject: cut, options: [.sortedKeys, .withoutEscapingSlashes])
                do {
                    _ = try GuestBrowserMessage.decodeHeader(payload: Array(payload))
                    Issue.record("\(name) without \(key) was taken")
                } catch {
                    #expect(error.message.contains("missing field"), "\(name) without \(key)")
                }
            }
        }
    }

    @Test func badHostMessagesAreNotEncoded() {
        var stray = BrowserInput(target: "A", kind: .text)
        stray.text = "x"
        stray.x = 3
        var empty = BrowserInput(target: "A", kind: .text)
        empty.text = ""
        var wrongEvent = BrowserInput(target: "A", kind: .mouse)
        (wrongEvent.event, wrongEvent.button) = ("keyDown", "left")
        let bad: [HostBrowserMessage] = [
            .input(stray), .input(empty), .input(wrongEvent),
            .watch(BrowserWatch(target: "A", maxWidth: BrowserLimits.frameSide + 1, maxHeight: 1)),
            .action(BrowserAction(kind: .navigate, target: "A")),
            .action(BrowserAction(kind: .close)),
            .action(BrowserAction(kind: .reload, target: "A", url: "https://x/")),
            .dialogAnswer(BrowserDialogAnswer(id: "", accept: false)),
        ]
        for message in bad {
            #expect(throws: AviaryError.self, "\(message.typeName)") { _ = try message.encoded() }
        }
    }

    @Test func guestChecksRefuseBadValues() {
        let bad: [GuestBrowserMessage] = [
            .tabs(
                BrowserTabs(
                    tabs: [
                        BrowserTab(id: "A", title: "", url: "", loading: false),
                        BrowserTab(id: "A", title: "", url: "", loading: false),
                    ],
                    agentTarget: "", viewed: "")),
            .tabs(
                BrowserTabs(
                    tabs: [BrowserTab(id: "A", title: "", url: "", loading: false)],
                    agentTarget: "", viewed: "B")),
            .tabs(
                BrowserTabs(
                    tabs: [BrowserTab(id: "A", title: "a\u{7}b", url: "", loading: false)],
                    agentTarget: "", viewed: "")),
            .downloads([
                BrowserDownload(id: "g", name: "../x", bytes: 0, total: 0, state: .completed)
            ]),
            .downloads([BrowserDownload(id: "g", name: "x", bytes: -1, total: 0, state: .completed)]
            ),
            .frame(BrowserPicture(target: "A", seq: 1, width: 0, height: 1, body: Self.body)),
        ]
        for message in bad {
            #expect(throws: AviaryError.self, "\(message.typeName)") { try message.validate() }
        }
    }

    static func picture(_ width: Int, _ height: Int, _ body: [UInt8]) throws -> [UInt8] {
        let json =
            #"{"height":\#(height),"seq":1,"target":"A1B2","type":"browserFrame","width":\#(width)}"#
        return try Frame(type: BrowserFrameType.json, payload: Array(json.utf8)).encoded()
            + bodyHeader(body.count) + body
    }

    /// Security: the JPEG's own SOF size must be the header's and at most 4096; a
    /// small body that claims a large picture is refused.
    @Test func aForgedPictureSizeIsRefused() throws {
        let cases: [(String, Int, Int, [UInt8])] = [
            ("bomb under a small header", 1, 1, Self.jpeg(sof: 0xC0, width: 65500, height: 65500)),
            ("larger than the header", 1280, 800, Self.jpeg(sof: 0xC2, width: 1281, height: 800)),
            ("over 4096", 4096, 4096, Self.jpeg(sof: 0xC0, width: 4097, height: 4096)),
            ("no SOF", 1280, 800, [0xFF, 0xD8, 0xFF, 0xD9]),
            ("scan before SOF", 1280, 800, [0xFF, 0xD8, 0xFF, 0xDA, 0x00, 0x02, 0xFF, 0xD9]),
            ("segment cut short", 1280, 800, [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x40, 0x00]),
            ("DHT is not a SOF", 1280, 800, Self.jpeg(sof: 0xC4, width: 1280, height: 800)),
        ]
        for (name, width, height, body) in cases {
            let bytes = try Self.picture(width, height, body)
            #expect(throws: AviaryError.self, "\(name)") {
                _ = try BrowserStreamDecoder.decodeAll(bytes)
            }
        }
        let app: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46, 0xFF] + Self.body[2...]
        #expect(GuestBrowserMessage.jpegSize(app).map { [$0.width, $0.height] } == [1280, 800])
    }

    /// Security: an `Input.*` event's detail never carries typed text.
    @Test func anInputEventCarriesNoTypedText() throws {
        let typed =
            #"{"actor":"person","detail":"hunter2","method":"Input.insertText","target":"A1B2","#
            + #""type":"browserEvent","url":""}"#
        let enter =
            #"{"actor":"person","detail":"Enter","method":"Input.dispatchKeyEvent","#
            + #""target":"A1B2","type":"browserEvent","url":""}"#
        guard case .event(let a) = try GuestBrowserMessage.decodeHeader(payload: Array(typed.utf8)),
            case .event(let b) = try GuestBrowserMessage.decodeHeader(payload: Array(enter.utf8))
        else {
            Issue.record("not events")
            return
        }
        #expect(a.detail == "")
        #expect(b.detail == "Enter")
    }

    /// Security: control, format and separator characters leave a download name; a
    /// leading dot is refused.
    @Test func downloadNamesAreCleaned() throws {
        let json =
            #"{"items":[{"bytes":1,"id":"g","name":"invoice\u202Efdp.exe\u2028","#
            + #""state":"completed","total":1}],"type":"browserDownloads"}"#
        guard
            case .downloads(let items) = try GuestBrowserMessage.decodeHeader(
                payload: Array(json.utf8))
        else {
            Issue.record("not downloads")
            return
        }
        #expect(items.first?.name == "invoicefdp.exe")
        for name in [".envrc", "\u{202E}.npmrc", "..", "a/b", "\u{200B}"] {
            let message = GuestBrowserMessage.downloads([
                BrowserDownload(id: "g", name: name, bytes: 0, total: 0, state: .completed)
            ])
            #expect(throws: AviaryError.self, "\(name)") { try message.validate() }
        }
    }

    struct Refused: Decodable {
        let name: String
        let hex: String
        let error: String
    }

    /// The refused frames shared with the Go side, each refused with its text.
    @Test func theSharedRefusedFramesAreRefused() throws {
        let url = GuestFixtures.folder.appending(path: "browser/refused.json")
        let cases = try JSONDecoder().decode([Refused].self, from: Data(contentsOf: url))
        #expect(!cases.isEmpty)
        for refused in cases {
            let hex = Array(refused.hex.utf8)
            var bytes: [UInt8] = []
            var index = 0
            while index < hex.count {
                bytes.append(
                    UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16)!)
                index += 2
            }
            do {
                _ = try BrowserStreamDecoder.decodeAll(bytes)
                Issue.record("\(refused.name) was taken")
            } catch {
                #expect(
                    error.message.lowercased().contains(refused.error.lowercased()),
                    "\(refused.name): \(error.message)")
            }
        }
    }

    /// Security: a chooser answer with a path that is not clean or holds "..", with
    /// cancel and paths, or with neither, is refused before it is sent.
    @Test func chooserAnswersThatAreNotCleanAreRefused() {
        let bad: [BrowserFileChooserAnswer] = [
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work/../etc/shadow"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work/.."]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["work/a"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work//a"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work/./a"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work/a/"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: ["/work/a\nb"]),
            BrowserFileChooserAnswer(id: "f1", cancel: true, paths: ["/work/a"]),
            BrowserFileChooserAnswer(id: "f1", cancel: false, paths: []),
        ]
        for answer in bad {
            #expect(throws: AviaryError.self, "\(answer.paths)") {
                _ = try HostBrowserMessage.fileChooserAnswer(answer).encoded()
            }
        }
    }

    /// Security: a cancel carries no credentials, and an answer never prints them.
    @Test func authAnswerHidesItsCredentials() {
        let cancel = BrowserAuthAnswer(id: "a1", cancel: true, password: "x")
        #expect(throws: AviaryError.self) {
            _ = try HostBrowserMessage.authAnswer(cancel).encoded()
        }
        let answer = BrowserAuthAnswer(id: "a1", cancel: false, user: "raven", password: "pW-9fake")
        let printed = "\(answer) \(String(describing: HostBrowserMessage.authAnswer(answer)))"
        #expect(!printed.contains("pW-9fake"))
        #expect(!printed.contains("raven"))
    }

    /// Security: a selection over 64 KiB from the guest is refused; at the cap it passes.
    @Test func aSelectionOverTheCapIsRefused() throws {
        func frame(_ text: String) throws -> [UInt8] {
            let payload = try WireJSON.encode(
                .object([
                    "type": .string("browserSelection"), "target": .string("A1B2"),
                    "text": .string(text),
                ]))
            return try Frame(type: BrowserFrameType.json, payload: payload).encoded()
        }
        let atCap = String(repeating: "a", count: BrowserLimits.selectionBytes)
        #expect(try BrowserStreamDecoder.decodeAll(frame(atCap)).count == 1)
        #expect(throws: AviaryError.self) {
            _ = try BrowserStreamDecoder.decodeAll(frame(atCap + "a"))
        }
    }
}
