import Foundation
import Testing

@testable import AviaryKit

/// 0.5.1 P3 and P4 on the host's side of the browser channel: the optional view members of
/// `browserWatch` and the start page of `browserProfile restore`.
@Suite struct BrowserViewMessageTests {
    private func json(_ message: HostBrowserMessage) throws -> [String: Any] {
        let bytes = try message.payload()
        return try #require(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
    }

    @Test func watchCarriesTheViewOnlyWhenSet() throws {
        let plain = try json(.watch(BrowserWatch(target: "P1", maxWidth: 640, maxHeight: 400)))
        #expect(plain["viewWidth"] == nil && plain["scale"] == nil)
        let view = try json(
            .watch(
                BrowserWatch(
                    target: "P1", maxWidth: 1600, maxHeight: 1000, viewWidth: 800,
                    viewHeight: 500, scale: 2)))
        #expect(view["viewWidth"] as? Int == 800)
        #expect(view["viewHeight"] as? Int == 500)
        #expect(view["scale"] as? Int == 2)
    }

    /// Negative: a view out of the wire's range is never sent.
    @Test func watchViewOutOfRangeIsRefused() {
        let bad = [
            BrowserWatch(target: "P1", maxWidth: 1, maxHeight: 1, viewWidth: 800),
            BrowserWatch(
                target: "P1", maxWidth: 1, maxHeight: 1, viewWidth: 31, viewHeight: 500, scale: 1),
            BrowserWatch(
                target: "P1", maxWidth: 1, maxHeight: 1, viewWidth: 4097, viewHeight: 500,
                scale: 1),
            BrowserWatch(
                target: "P1", maxWidth: 1, maxHeight: 1, viewWidth: 800, viewHeight: 500,
                scale: 4),
        ]
        for watch in bad {
            #expect(throws: AviaryError.self) { _ = try HostBrowserMessage.watch(watch).encoded() }
        }
    }

    @Test func restoreCarriesTheStartPage() throws {
        let m = try json(.profile(.restore, startPage: "https://iraven.io"))
        #expect(m["startPage"] as? String == "https://iraven.io")
        #expect(try json(.profile(.restore))["startPage"] == nil)
        #expect(try json(.profile(.restore, startPage: "about:blank"))["startPage"] != nil)
    }

    /// The cases shared with `guest/linux/internal/proto/browser_view_test.go`:
    /// both sides accept exactly the same set.
    static let startPageCases: [String: Bool] = [
        "about:blank": true,
        "https://iraven.io": true,
        "https://iraven.io/": true,
        "http://127.0.0.1:8080/a?b=c": true,
        "https://a-b.example.com:443/p%20q#frag": true,
        "http://[::1]:8080/": true,
        "https://%41.com": false,
        "https://a%2e.com/": false,
        "https://a.example/%zz": false,
        "https://a.example/%4": false,
        "javascript:alert(1)": false,
        "file:///etc/passwd": false,
        "chrome://settings": false,
        "data:text/html,x": false,
        "--remote-debugging-port=9223": false,
        "https://user:pw@a.example/": false,
        "https://a.example/ b": false,
        "https://a.example/\n": false,
        "https:///nohost": false,
        "https://": false,
        "about:blank#x": false,
        "ftp://a.example/": false,
        "HTTPS://a.example/": false,
        "https://a.example:0/": false,
        "https://a.example:65536/": false,
        "https://a.example:/": false,
        "https://[]/": false,
        "https://[::1]x/": false,
        "https://a_b.example/": false,
        "https://\u{e9}.example/": false,
        "": false,
    ]

    @Test func startPageCasesShared() {
        for (page, want) in Self.startPageCases {
            #expect(BrowserStartPage.isPage(page) == want, "\(page)")
        }
        #expect(
            !BrowserStartPage.isPage("https://a.example/" + String(repeating: "a", count: 8192)))
    }

    /// Negative: no start page on save or off, and none the grammar refuses.
    @Test func badStartPagesAreRefused() {
        #expect(throws: AviaryError.self) {
            _ = try HostBrowserMessage.profile(.save, startPage: "https://a.example/").encoded()
        }
        for (page, ok) in Self.startPageCases where !ok && !page.isEmpty {
            #expect(throws: AviaryError.self, "\(page)") {
                _ = try HostBrowserMessage.profile(.restore, startPage: page).encoded()
            }
        }
        #expect(BrowserStartPage.isValid(""))
        #expect(BrowserStartPage.wire("") == "about:blank")
    }
}
