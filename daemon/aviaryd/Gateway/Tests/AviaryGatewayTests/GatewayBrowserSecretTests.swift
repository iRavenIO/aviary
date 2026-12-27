import AviaryCredentials
import Foundation
import Testing

@testable import AviaryGateway

/// `set-browser-secret`, for av-injector only (Go `wire.SetBrowserSecret`).
@Suite struct GatewayBrowserSecretTests {
    static let real = "Hunter2!realpw"
    static let fake = "Abcdef3-abcdef"

    private func text(_ frame: GatewayFrame) -> String {
        String(decoding: frame.bytes.dropFirst(4), as: UTF8.self)
    }

    @Test func theFrameHasTheGoForm() throws {
        let item = GatewayBrowserSecret(
            scope: "run-01abc", site: "www.example.com", fake: Self.fake,
            secret: try Secret(text: Self.real))
        let frame = try GatewayWire.frame(.setBrowserSecret(item))
        #expect(
            text(frame)
                == #"{"version":1,"type":"set-browser-secret","body":{"scope":"run-01abc","site":"www.example.com","fake":"\#(Self.fake)","secret":"\#(Self.real)"}}"#
        )
        #expect(!String(describing: item).contains("Hunter2"))
        #expect(!String(describing: frame).contains("Hunter2"))
    }

    /// A field binding and its drop. A drop carries no value.
    @Test func aFieldFrameAndADrop() throws {
        let item = GatewayBrowserSecret(
            scope: "run-01abc", site: "www.example.com", fake: "Abcdef3{abcdef",
            secret: try Secret(text: Self.real), field: "0a1b")
        let frame = try GatewayWire.frame(.setBrowserSecret(item))
        #expect(text(frame).hasSuffix(#""secret":"\#(Self.real)","field":"0a1b"}}"#))
        let drop = GatewayBrowserSecret(
            scope: "run-01abc", site: "www.example.com", fake: "",
            secret: try Secret(text: "stand-in"), field: "0a1b", drop: true)
        let dropText = text(try GatewayWire.frame(.setBrowserSecret(drop)))
        #expect(dropText.hasSuffix(#""fake":"","secret":"","field":"0a1b","drop":true}}"#))
        #expect(!dropText.contains("stand-in"))
    }

    /// Negative: a bad field id, a drop with a fake, a field on an HTTP sign-in, and a
    /// fake with a quote or backslash are refused.
    @Test func badFieldFramesAreRefused() throws {
        let s = try Secret(text: Self.real)
        let cases = [
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: Self.fake, secret: s, field: "A"),
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: Self.fake, secret: s, field: "a",
                drop: true),
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: "", secret: s, drop: true),
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: Self.fake, secret: s, user: "u",
                basic: true, field: "a"),
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: "Abcdef3\\abcdef", secret: s),
            GatewayBrowserSecret(
                scope: "run-01abc", site: "example.com", fake: "Abcdef3\"abcdef", secret: s),
        ]
        for item in cases {
            #expect(throws: GatewayWireError.self) {
                _ = try GatewayWire.frame(.setBrowserSecret(item))
            }
        }
    }

    /// Negative: a fake not of the secret's shape, a short secret, a bad scope or site is
    /// refused before a frame is made, and no error names the secret.
    @Test func badFramesAreRefused() throws {
        let cases: [(String, String, String, String)] = [
            ("run-01abc", "www.example.com", Self.real, Self.real),
            ("run-01abc", "www.example.com", "abcdefgh1", "Abcdefgh1"),
            ("run-01abc", "www.example.com", "abc-1", "abc!1"),
            ("run_01ABC", "www.example.com", Self.fake, Self.real),
            ("run-01abc", "localhost", Self.fake, Self.real),
            ("run-01abc", "", Self.fake, Self.real),
        ]
        for (scope, site, fake, real) in cases {
            let item = GatewayBrowserSecret(
                scope: scope, site: site, fake: fake, secret: try Secret(text: real))
            do {
                _ = try GatewayWire.frame(.setBrowserSecret(item))
                Issue.record("taken: \(scope) \(site)")
            } catch {
                #expect(!"\(error)".contains("Hunter2") && !"\(error)".contains("abc!1"))
            }
        }
    }
}
