import AviaryKit
import AviaryStorage
import Foundation
import LocalAuthentication
import Security
import Synchronization
import Testing

@testable import AviaryCredentials

/// The Keychain items of the seal keys. These tests check the
/// queries only and never call the Keychain.
@Suite struct KeychainSealKeyStoreTests {
    let other = KeychainScope(
        root: "/tmp/aviary-seal-test", realRoot: "/Users/someone/.aviary", resolve: { _ in nil })

    @Test func realScopeUsesTheRealService() {
        #expect(KeychainSealKeyStore.service(for: .real) == "com.iraven.aviary.seal")
    }

    // Security negative: another root never names the real service, so a test or preview
    // daemon cannot read or add the real seal keys.
    @Test func otherScopeHasItsOwnService() {
        let service = KeychainSealKeyStore.service(for: other)
        #expect(service != KeychainSealKeyStore.realService)
        #expect(service.hasPrefix("com.iraven.aviary.seal.root-"))
        #expect(!service.hasSuffix("."))
        let query = KeychainSealKeyStore.readQuery(.mlDsa87, scope: other)
        #expect(query[kSecAttrService as String] as? String == service)
    }

    @Test func itemsAreLocalAndNeverSynchronised() {
        for account in SealKeyAccount.allCases {
            let query = KeychainSealKeyStore.addQuery(account, data: Data([1]), scope: .real)
            #expect(query[kSecAttrAccount as String] as? String == account.rawValue)
            #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect((query[kSecAttrSynchronizable as String] as? Bool) == false)
            #expect(
                query[kSecAttrAccessible as String] as? String
                    == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        }
        #expect(SealKeyAccount.mlDsa87.rawValue == "mldsa87")
        #expect(SealKeyAccount.p384.rawValue == "p384")
    }

    // Security negative : every query carries a context that does not
    // allow interaction, so the Keychain never shows a prompt the daemon would wait on.
    @Test func everyQueryForbidsAPrompt() {
        for account in SealKeyAccount.allCases {
            for query in [
                KeychainSealKeyStore.readQuery(account, scope: other),
                KeychainSealKeyStore.addQuery(account, data: Data([1]), scope: other),
            ] {
                let context = query[kSecUseAuthenticationContext as String] as? LAContext
                #expect(context?.interactionNotAllowed == true)
            }
        }
    }

    // Security negative : a status that wants the person is "unavailable", never
    // "not found", so `loadOrCreate` never makes a new key over a key it could not read.
    @Test func aRefusedReadIsUnavailableNotMissing() {
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled] {
            let error = KeychainSealKeyStore.failure("read", .p384, status)
            #expect((error as? SealKeyError) == .unavailable(.p384, status))
        }
        #expect(KeychainSealKeyStore.failure("read", .p384, errSecIO) is AviaryError)
        let store = RefusingStore()
        #expect(throws: SealKeyError.self) { try SealKeys.loadOrCreate(from: store) }
        #expect(store.added.withLock { $0 } == 0)
    }
}

/// A store whose Keychain refuses every read, as one that would need a prompt.
private final class RefusingStore: SealKeyStore, Sendable {
    let added = Mutex(0)

    func read(_ account: SealKeyAccount) throws -> Data? {
        throw KeychainSealKeyStore.failure("read", account, errSecInteractionNotAllowed)
    }

    func add(_ account: SealKeyAccount, _ data: Data) throws {
        added.withLock { $0 += 1 }
    }
}
