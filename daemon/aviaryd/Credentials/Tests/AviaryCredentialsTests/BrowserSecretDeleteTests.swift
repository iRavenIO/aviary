import AviaryKit
import Testing

@testable import AviaryCredentials

/// A scope's Keychain passwords go with the scope; a form password does not overwrite
/// another item of the same host. Memory store only.
@Suite struct BrowserSecretDeleteTests {
    @Test func deleteRemovesOnlyTheScope() throws {
        let store = MemoryBrowserSecretStore()
        try store.save(
            scope: "run-a1", site: "example.com", user: "", secret: Secret(text: "Password-1"))
        try store.save(
            scope: "run-a1", site: "other.org", user: "me", secret: Secret(text: "Password-2"))
        try store.save(
            scope: "run-a12", site: "example.com", user: "", secret: Secret(text: "Password-3"))
        #expect(try store.delete(scope: "run-a1") == 2)
        #expect(store.saved.count == 1)
        #expect(
            try store.items() == [
                BrowserSecretItem(scope: "run-a12", site: "example.com", user: "")
            ])
    }

    /// Negative: two form passwords (user "") of one host are two items, not one replaced.
    @Test func aFormPasswordNeverOverwritesAnother() throws {
        let store = MemoryBrowserSecretStore()
        let a = try store.save(
            scope: "all", site: "example.com", user: "", secret: Secret(text: "Password-1"))
        let b = try store.save(
            scope: "all", site: "example.com", user: "", secret: Secret(text: "Password-2"))
        #expect(a != b)
        #expect(store.saved.map(\.value) == [Array("Password-1".utf8), Array("Password-2".utf8)])
        // A named user still replaces its own item.
        let c = try store.save(
            scope: "all", site: "example.com", user: "me", secret: Secret(text: "Password-3"))
        let d = try store.save(
            scope: "all", site: "example.com", user: "me", secret: Secret(text: "Password-4"))
        #expect(c == d)
    }

    @Test func serviceNamesParse() {
        let item = BrowserSecretItem.parse(
            service: "p.browser.secret.project-0123456789abcdef.www.example.com.3",
            prefix: "p.browser.secret.", user: "u")
        #expect(
            item
                == BrowserSecretItem(
                    scope: "project-0123456789abcdef", site: "www.example.com", user: "u"))
        #expect(BrowserSecretItem.parse(service: "other.x.y.1", prefix: "p.", user: "") == nil)
    }
}
