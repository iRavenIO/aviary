import Foundation
import Testing

@testable import AviaryKit

/// The host numbers its inputs and actions (`n`), and the guest's focus report echoes one
/// (`echo`). Both are optional on the wire: 0 is left off, and a present 0 is refused. The
/// refusals are in the shared fixture `tests/fixtures/vsock/browser/refused.json`.
@Suite struct BrowserEchoTests {
    private static func frame(_ json: String) -> [UInt8] {
        let body = Array(json.utf8)
        return [0, 0, 0, UInt8(body.count), 1] + body
    }

    @Test func inputsAndActionsCarryTheirNumber() throws {
        var input = BrowserInput(target: "A1B2", kind: .text)
        input.text = "a"
        let plain = String(decoding: try HostBrowserMessage.input(input).encoded(), as: UTF8.self)
        #expect(!plain.contains("\"n\":"))
        input.n = 5
        let numbered = String(
            decoding: try HostBrowserMessage.input(input).encoded(), as: UTF8.self)
        #expect(numbered.contains("\"n\":5"))
        let action = BrowserAction(kind: .reload, target: "A1B2", n: 7)
        let acted = String(decoding: try HostBrowserMessage.action(action).encoded(), as: UTF8.self)
        #expect(acted.contains("\"n\":7"))
        // Negative: a negative number is never sent.
        input.n = -1
        #expect(throws: AviaryError.self) { _ = try HostBrowserMessage.input(input).encoded() }
    }

    @Test func focusEchoIsReadAndOptional() throws {
        let base = #""autocomplete":"","host":"a.example","kind":"secret","target":"A1B2""#
        func focus(echo: Int = 0) -> BrowserFocus {
            BrowserFocus(
                target: "A1B2", kind: .secret, autocomplete: "", host: "a.example", echo: echo)
        }
        let old = try BrowserStreamDecoder.decodeAll(
            Self.frame("{\(base),\"type\":\"browserFocus\"}"))
        #expect(old == [.focus(focus())])
        let new = try BrowserStreamDecoder.decodeAll(
            Self.frame("{\(base),\"echo\":9,\"type\":\"browserFocus\"}"))
        #expect(new == [.focus(focus(echo: 9))])
        // The XPC row keeps the echo; a report without one has none.
        #expect(BrowserFocusRow(focus()).echo == nil)
        #expect(BrowserFocusRow(focus(echo: 3)).echo == 3)
    }

    /// Review C1 and C2: a focus report names the field, why it is secret and whether keys
    /// were dropped; each is optional, present only when set. Negative: an empty field, a
    /// reason on a field that is not secret, an unknown reason and a false `dropped` are
    /// refused.
    @Test func focusFieldReasonDropped() throws {
        let base = #""autocomplete":"","host":"a.example","kind":"secret","target":"A1B2""#
        let got = try BrowserStreamDecoder.decodeAll(
            Self.frame(
                "{\(base),\"dropped\":true,\"field\":\"f3\",\"reason\":\"sticky\",\"type\":\"browserFocus\"}"
            ))
        #expect(
            got == [
                .focus(
                    BrowserFocus(
                        target: "A1B2", kind: .secret, autocomplete: "", host: "a.example",
                        field: "f3", reason: "sticky", dropped: true))
            ])
        let row = BrowserFocusRow(
            BrowserFocus(
                target: "A1B2", kind: .secret, autocomplete: "", host: "", field: "f3",
                reason: "name"))
        #expect(row.field == "f3" && row.reason == "name" && row.dropped == nil)
        let text = #""autocomplete":"","host":"a.example","kind":"text","target":"A1B2""#
        for bad in [
            "{\(base),\"field\":\"\",\"type\":\"browserFocus\"}",
            "{\(base),\"dropped\":false,\"type\":\"browserFocus\"}",
            "{\(base),\"reason\":\"guess\",\"type\":\"browserFocus\"}",
            "{\(text),\"reason\":\"type\",\"type\":\"browserFocus\"}",
        ] {
            #expect(throws: (any Error).self) {
                _ = try BrowserStreamDecoder.decodeAll(Self.frame(bad))
            }
        }
    }

    /// A key or text input carries the field and whether it is secret; false and
    /// "" are left off. Negative: a mouse input with a field is refused.
    @Test func inputCarriesField() throws {
        var input = BrowserInput(target: "A1B2", kind: .text)
        input.text = "a"
        input.field = "f1"
        input.secret = true
        let wire = String(decoding: try HostBrowserMessage.input(input).encoded(), as: UTF8.self)
        #expect(wire.contains(#""field":"f1""#) && wire.contains(#""secret":true"#))
        input.secret = false
        let plain = String(decoding: try HostBrowserMessage.input(input).encoded(), as: UTF8.self)
        #expect(!plain.contains("secret"))
        var mouse = BrowserInput(target: "A1B2", kind: .mouse)
        mouse.event = "mousePressed"
        mouse.button = "left"
        mouse.field = "f1"
        #expect(throws: AviaryError.self) { _ = try HostBrowserMessage.input(mouse).encoded() }
    }
}
