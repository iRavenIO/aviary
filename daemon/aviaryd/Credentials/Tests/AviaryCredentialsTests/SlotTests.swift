import AviaryKit
import Foundation
import Security
import Testing

@testable import AviaryCredentials

@Suite struct SlotTests {
    @Test(arguments: ["a", "anthropic", "github-2", "0x", String(repeating: "a", count: 64)])
    func acceptsValidNames(name: String) throws {
        #expect(try SlotName(name).rawValue == name)
    }

    @Test(arguments: [
        "", "-a", "A", "anthropic.key", "../etc", "a/b", "a b", "a\n", "a\0", "ä",
        "a_b", String(repeating: "a", count: 65), secretMarker,
    ])
    func refusesInvalidNamesWithoutEchoingThem(name: String) {
        #expect(!SlotName.isValid(name))
        do {
            _ = try SlotName(name)
            Issue.record("accepted \(name.debugDescription)")
        } catch {
            expectNoMarker(in: error)
            #expect((error as? AviaryError)?.code == .invalidState)
        }
    }

    @Test(arguments: [
        CredentialKind.header(name: "x-api-key", format: "{secret}"),
        .header(name: "authorization", format: "Bearer {secret}"),
        .header(name: "x-token", format: String(repeating: "p", count: 32) + "{secret}"),
        .header(name: "x-token", format: " !~{}{secret}"),
        .basicAuth,
    ])
    func acceptsValidKinds(kind: CredentialKind) throws {
        try kind.validate()
        let columns = kind.columns
        #expect(CredentialKind.fromColumns(header: columns.header, format: columns.format) == kind)
    }

    @Test func theHeaderNameIsStoredInLowerCase() throws {
        let kind = CredentialKind.header(name: "X-Api-KEY", format: "Bearer {secret}")
        try kind.validate()
        #expect(kind.columns.header == "x-api-key")
        #expect(CredentialKind.basicAuth.columns.header == "authorization")
    }

    static let badFormats: [String] = [
        "token={secret};", "{secret} ", "{secret}\r\n",
        String(repeating: "p", count: 33) + "{secret}",
        "\u{A0}{secret}", "\u{FEFF}{secret}", "\t{secret}", "{secret}{secret}", "{secret",
        "", "x{secret}" + secretMarker,
    ]

    /// A format the wire cannot carry is refused (ruling G19, A-9): text after `{secret}`, a
    /// prefix over 32 bytes, or a prefix byte outside 0x20 to 0x7E. The error text never
    /// repeats the format.
    @Test(arguments: badFormats)
    func refusesFormatsTheWireCannotCarry(format: String) {
        do {
            try CredentialKind.header(name: "x-api-key", format: format).validate()
            Issue.record("accepted a bad format")
        } catch {
            expectNoMarker(in: error)
            #expect((error as? AviaryError)?.code == .invalidState)
            #expect((error as? AviaryError)?.message.contains("nothing after it") == true)
        }
    }

    @Test(arguments: [
        CredentialKind.header(name: "", format: "{secret}"),
        .header(name: "x-api-key\r\nX-Evil", format: "{secret}"),
        .header(name: "x api key", format: "{secret}"),
        .header(name: "x-api-key:", format: "{secret}"),
        .header(name: "x-api-key", format: "no marker"),
        .header(name: "x-api-key", format: "{secret}{secret}"),
        .header(name: "x-api-key", format: "{secret}\r\nX-Evil: 1"),
        .header(name: "Authorization", format: "Basic {secret}"),
        .header(name: "authorization", format: "Basic x{secret}"),
        .header(name: String(repeating: "a", count: 257), format: "{secret}"),
    ])
    func refusesInvalidKinds(kind: CredentialKind) {
        #expect(throws: AviaryError.self) { try kind.validate() }
    }

    @Test func keychainQueriesUseTheAviaryServiceAndStayOnThisDevice() throws {
        let slot = try SlotName("anthropic")
        #expect(
            KeychainSecretStore.serviceName(for: slot) == "com.iraven.aviary.credential.anthropic")
        let base = KeychainSecretStore.baseQuery(for: slot)
        #expect(base[kSecClass as String] as! CFString == kSecClassGenericPassword)
        #expect(
            base[kSecAttrService as String] as? String == "com.iraven.aviary.credential.anthropic")
        #expect(base[kSecAttrAccount as String] as? String == "anthropic")
        #expect(base[kSecAttrSynchronizable as String] as? Bool == false)
        let add = KeychainSecretStore.addQuery(for: slot, data: Data("x".utf8))
        #expect(
            add[kSecAttrAccessible as String] as! CFString
                == kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        #expect(add[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(add[kSecValueData as String] as? Data == Data("x".utf8))
        let read = KeychainSecretStore.readQuery(for: slot)
        #expect(read[kSecMatchLimit as String] as! CFString == kSecMatchLimitOne)
        #expect(read[kSecValueData as String] == nil)
    }
}
