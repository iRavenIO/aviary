import AviaryCredentials
import AviaryKit
import Testing

/// The names of the Keychain items of typed browser passwords. No test here touches
/// a Keychain: the memory store stands in, and the Keychain store is only asked for names.
@Suite struct BrowserSecretStoreTests {
    @Test func itemsAreNamedPerScopeSiteAndUser() throws {
        let store = MemoryBrowserSecretStore(prefix: BrowserSecretNames.realPrefix)
        let a = try store.save(
            scope: "run-01abc", site: "example.com", user: "kim", secret: Secret(text: "password-1")
        )
        let b = try store.save(
            scope: "run-01abc", site: "example.com", user: "lee", secret: Secret(text: "password-2")
        )
        let again = try store.save(
            scope: "run-01abc", site: "example.com", user: "kim", secret: Secret(text: "password-3")
        )
        #expect(a == "com.iraven.aviary.browser.secret.run-01abc.example.com.1")
        #expect(b == "com.iraven.aviary.browser.secret.run-01abc.example.com.2")
        #expect(again == a)
        #expect(store.saved.count == 2)
        #expect(store.saved[0].value == Array("password-3".utf8))
        #expect(store.saved[0].label == "Aviary browser: example.com kim")
    }

    /// Negative: a scope or site that would change the shape of a service name is refused, and
    /// nothing is kept.
    @Test func badNamesAreRefused() throws {
        let store = MemoryBrowserSecretStore()
        for (scope, site) in [
            ("run-1", ""), ("", "example.com"), ("run 1", "example.com"),
            ("run-1", "example.com evil"), ("RUN-1", "example.com"), ("run-1", "a/b"),
        ] {
            #expect(throws: AviaryError.self) {
                try store.save(
                    scope: scope, site: site, user: "kim", secret: Secret(text: "password-1"))
            }
        }
        #expect(throws: AviaryError.self) {
            try store.save(
                scope: "run-1", site: "example.com", user: "a\nb",
                secret: Secret(text: "password-1"))
        }
        #expect(store.saved.isEmpty)
    }

    /// A daemon on a root that is not the real one never names the real root's items.
    @Test func aTestRootHasItsOwnPrefix() {
        let test = KeychainScope(root: "/tmp/sandbox/.aviary", realRoot: "/Users/a/.aviary")
        let prefix = BrowserSecretNames.prefix(for: test)
        #expect(prefix != BrowserSecretNames.realPrefix)
        #expect(!prefix.hasPrefix(BrowserSecretNames.realPrefix))
        #expect(BrowserSecretNames.prefix(for: .real) == BrowserSecretNames.realPrefix)
    }
}
