import AviaryStorage
import Foundation
import LocalAuthentication
import Security
import Testing

@testable import AviaryCredentials

/// The Keychain store of the marks. The last test uses the login Keychain, under a
/// scope of its own temporary root, and only when `AVIARY_KEYCHAIN_TESTS` is 1.
@Suite struct KeychainSealMarkStoreTests {
    private static func scope(_ root: String) -> KeychainScope {
        KeychainScope(root: root, realRoot: "/Users/somebody/.aviary")
    }

    // Security negative: a root that is not the real one has names of its own, apart from the
    // seal keys and from the real root.
    @Test func eachRootHasItsOwnService() {
        let other = Self.scope("/tmp/other")
        #expect(KeychainSealMarkStore.service(for: .real) == "com.iraven.aviary.seal-mark")
        let name = KeychainSealMarkStore.service(for: other)
        #expect(name.hasPrefix("com.iraven.aviary.seal-mark.root-"))
        #expect(name != KeychainSealMarkStore.service(for: Self.scope("/tmp/third")))
        #expect(name != KeychainSealKeyStore.service(for: other))
    }

    // Security negative: no query may show a prompt, and none may leave this Mac.
    @Test func everyQueryIsQuietAndLocal() throws {
        let scope = Self.scope("/tmp/other")
        for query in [
            KeychainSealMarkStore.baseQuery(device: "d", scope: scope),
            KeychainSealMarkStore.readQuery(device: "d", scope: scope),
            KeychainSealMarkStore.addQuery(device: "d", data: Data([1]), scope: scope),
        ] {
            let context = try #require(
                query[kSecUseAuthenticationContext as String] as? LAContext)
            #expect(context.interactionNotAllowed)
            #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(query[kSecAttrAccount as String] as? String == "d")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AVIARY_KEYCHAIN_TESTS"] == "1"))
    func aMarkIsWrittenReplacedAndRead() throws {
        let root = FileManager.default.temporaryDirectory.path + "/aviary-mark-" + UUID().uuidString
        let store = KeychainSealMarkStore(scope: Self.scope(root))
        let device = UUID().uuidString
        let own = KeychainSealMarkStore.baseQuery(device: device, scope: store.scope)
        defer {
            SecItemDelete(own as CFDictionary)
            #expect(SecItemCopyMatching(own as CFDictionary, nil) == errSecItemNotFound)
        }
        #expect(try store.read(device: device) == nil)
        for (name, size) in [("one run", 400), ("512 runs", 90_000)] {
            var times: [Double] = []
            for n in 0..<100 {
                let data = Data(repeating: UInt8(n), count: size)
                let start = ContinuousClock.now
                try store.write(device: device, data)
                times.append((ContinuousClock.now - start) / .milliseconds(1))
                if n == 99 { #expect(try store.read(device: device) == data) }
            }
            times.sort()
            print("mark write, \(name): median \(times[50]) ms, 95% \(times[95]) ms")
        }
    }
}
