import AviaryKit
import Foundation
import LocalAuthentication
import Security
import Synchronization
import Testing

@testable import AviaryCredentials

// Premium plan ruling G5: the reader of a Keychain item another program keeps on this Mac. Every
// test uses a fake reader or an injected Keychain call; none calls the Keychain.

/// A fake item. Records each service and mode asked for, and keeps the buffer it gave, so a
/// test can see that the parse zeroed it.
final class FakeHostKeychain: HostKeychainReading, @unchecked Sendable {
    let item = Mutex<Result<String, HostKeychainReadFailure>>(.failure(.notFound))
    let asked = Mutex<[String]>([])
    let modes = Mutex<[HostKeychainReadMode]>([])
    private let lock = NSLock()
    private var _given: WipedBytes?

    /// The last buffer given, still held here so its deinit cannot be what zeroed it.
    var given: WipedBytes? { lock.withLock { _given } }

    func readItem(service: String, mode: HostKeychainReadMode) throws(HostKeychainReadFailure)
        -> WipedBytes
    {
        asked.withLock { $0.append(service) }
        modes.withLock { $0.append(mode) }
        switch item.withLock({ $0 }) {
        case .success(let text):
            let bytes = WipedBytes(copying: Array(text.utf8))
            lock.withLock { _given = bytes }
            return bytes
        case .failure(let failure):
            throw failure
        }
    }

    /// True when the buffer given holds only zero bytes now.
    var givenIsZeroed: Bool {
        guard let given else { return false }
        return given.count > 0 && given.withBytes { $0.allSatisfy { $0 == 0 } }
    }
}

/// The Keychain call of `SecurityHostKeychainReader`, injected: records each query and answers
/// with a fixed status and data.
final class FakeCopyMatching: @unchecked Sendable {
    private let lock = NSLock()
    private var _queries: [[String: Any]] = []
    var status: OSStatus = errSecSuccess
    var data = Data("x".utf8)

    var queries: [[String: Any]] { lock.withLock { _queries } }

    var reader: SecurityHostKeychainReader {
        SecurityHostKeychainReader(
            copyMatching: { query, result in
                self.lock.withLock { self._queries.append(query as! [String: Any]) }
                if self.status == errSecSuccess { result.pointee = self.data as CFData }
                return self.status
            },
            loginKeychain: { "login-keychain-stand-in" as NSString },
            account: { "alice" })
    }
}

/// The marker the refresh token carries in every item of these tests.
let refreshMarker = "REFRESH-MARKER-5d1e8a77c2"

/// An item of Claude Code's shape. `expiresAt` in milliseconds since 1970.
func claudeItem(
    token: String = "sk-ant-oat01-ACCESS-0123456789abcdef", expiresAt: Int64 = 2_000_000_000_000
) -> String {
    """
    {"claudeAiOauth":{"accessToken":"\(token)","refreshToken":"sk-ant-ort01-\(refreshMarker)",\
    "expiresAt":\(expiresAt),"scopes":["user:inference","user:profile"],"nested":{"a":[1,{"b":null}]}},\
    "other":"\(refreshMarker)"}
    """
}

@Suite struct HostKeychainLinkTests {
    static let source = HostKeychainSource.allowed[0]
    static let prefix = "sk-ant-oat01-"
    /// Before the expiry of `claudeItem()`.
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    func links(_ fake: FakeHostKeychain) -> HostKeychainLinks {
        HostKeychainLinks(reader: fake, now: { Self.now })
    }

    func read(_ fake: FakeHostKeychain, mode: HostKeychainReadMode = .withoutPrompt)
        throws(AviaryError) -> HostKeychainToken
    {
        try links(fake).read(
            Self.source, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: mode)
    }

    /// Everything a failed read shows: the error in every textual form and the slot's note.
    func outward(_ error: AviaryError, _ links: HostKeychainLinks) -> String {
        (renderings(of: error) + [links.note(slot: "anthropic-link") ?? ""]).joined()
    }

    @Test func readsTheTokenAndTheExpiry() throws {
        let fake = FakeHostKeychain()
        fake.item.withLock { $0 = .success(claudeItem()) }
        let token = try read(fake)
        #expect(
            try token.secret.constantTimeEquals(
                Secret(text: "sk-ant-oat01-ACCESS-0123456789abcdef")))
        #expect(token.expiresAt == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(fake.asked.withLock { $0 } == ["Claude Code-credentials"])
        #expect(fake.modes.withLock { $0 } == [.withoutPrompt])
    }

    /// Security: the refresh token is never in the returned value, its textual forms, or the
    /// note.
    @Test func theRefreshTokenNeverLeavesTheReader() throws {
        let fake = FakeHostKeychain()
        fake.item.withLock { $0 = .success(claudeItem()) }
        let links = links(fake)
        let token = try links.read(
            Self.source, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: .withoutPrompt)
        for text in renderings(of: token) + renderings(of: token.secret) {
            #expect(!text.contains(refreshMarker))
            #expect(!text.contains("ACCESS-0123456789"))
        }
        token.secret.withBytes { bytes in
            #expect(!String(decoding: bytes, as: UTF8.self).contains(refreshMarker))
        }
        #expect(links.note(slot: "anthropic-link") == nil)
    }

    /// Security: the buffer the reader gave is zeroed once parsed, after a good read and after
    /// a failed parse, while the fake still holds it.
    @Test func theItemsBufferIsZeroedAfterTheParse() throws {
        for text in [claudeItem(), claudeItem(token: "sk-ant-api03-\(refreshMarker)"), "{"] {
            let fake = FakeHostKeychain()
            fake.item.withLock { $0 = .success(text) }
            _ = try? read(fake)
            #expect(fake.givenIsZeroed, "\(text)")
        }
    }

    /// Security: every failure is one plain sentence with no byte of the item, the refresh
    /// token included, and becomes the slot's note.
    @Test func everyFailureIsAPlainSentence() throws {
        let cases: [(Result<String, HostKeychainReadFailure>, HostKeychainReadMode, String)] = [
            (.failure(.notFound), .withoutPrompt, "Claude Code is not signed in on this Mac."),
            (
                .failure(.refused), .mayPrompt,
                "macOS did not let Aviary read the Claude Code sign-in of this Mac."
            ),
            (
                .failure(.refused), .withoutPrompt,
                "macOS did not let Aviary read the Claude Code sign-in. Choose the way again in "
                    + "Settings or with aviary sign-in."
            ),
            (
                .failure(.unavailable), .withoutPrompt,
                "This Aviary uses a test folder, so it does not read the Claude Code sign-in of "
                    + "this Mac. Sign in with a token instead: aviary sign-in."
            ),
            (
                .success("not json \(refreshMarker)"), .withoutPrompt,
                "The Claude Code sign-in of this Mac is not in a form Aviary can read."
            ),
            (
                .success(#"{"claudeAiOauth":{"refreshToken":"\#(refreshMarker)"}}"#), .mayPrompt,
                "The Claude Code sign-in of this Mac is not in a form Aviary can read."
            ),
            (
                .success(claudeItem(token: "sk-ant-api03-OTHER-\(refreshMarker)")), .mayPrompt,
                "The Claude Code sign-in of this Mac does not hold the kind of token this way "
                    + "needs."
            ),
            (
                .success(claudeItem(expiresAt: 1_800_000_000_000)), .withoutPrompt,
                "Open Claude Code on this Mac once, then try again."
            ),
        ]
        for (item, mode, sentence) in cases {
            let fake = FakeHostKeychain()
            fake.item.withLock { $0 = item }
            let links = links(fake)
            do {
                _ = try links.read(
                    Self.source, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: mode)
                Issue.record("read, but it should fail: \(sentence)")
            } catch {
                #expect(error.message == sentence)
                #expect(links.note(slot: "anthropic-link") == sentence)
                let shown = outward(error, links)
                #expect(!shown.contains(refreshMarker))
                #expect(!shown.contains("not json"))
            }
        }
    }

    /// A good read after a failed one clears the note.
    @Test func aGoodReadClearsTheNote() throws {
        let fake = FakeHostKeychain()
        let links = links(fake)
        #expect(throws: AviaryError.self) {
            _ = try links.read(
                Self.source, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: .mayPrompt)
        }
        #expect(links.note(slot: "anthropic-link") != nil)
        fake.item.withLock { $0 = .success(claudeItem()) }
        _ = try links.read(
            Self.source, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: .mayPrompt)
        #expect(links.note(slot: "anthropic-link") == nil)
    }

    /// Security: a token with five minutes or less left, or only the prefix, is refused.
    @Test func theBoundaries() {
        let fake = FakeHostKeychain()
        // `now` plus exactly five minutes, in milliseconds.
        fake.item.withLock { $0 = .success(claudeItem(expiresAt: 1_900_000_300_000)) }
        #expect(throws: AviaryError.self) { _ = try read(fake) }
        fake.item.withLock { $0 = .success(claudeItem(expiresAt: 1_900_000_300_001)) }
        #expect((try? read(fake)) != nil)
        fake.item.withLock { $0 = .success(claudeItem(token: Self.prefix)) }
        #expect(throws: AviaryError.self) { _ = try read(fake) }
    }

    /// Security: an item over 64 KiB is refused before the parse; one of exactly 64 KiB is read.
    @Test func theItemIsCappedAt64KiB() throws {
        let item = claudeItem()
        let fake = FakeHostKeychain()
        let fits = item + String(repeating: " ", count: 64 * 1024 - item.utf8.count)
        fake.item.withLock { $0 = .success(fits) }
        #expect((try? read(fake)) != nil)
        fake.item.withLock { $0 = .success(fits + " ") }
        #expect(throws: AviaryError.self) { _ = try read(fake) }
        #expect(fake.givenIsZeroed)
    }

    /// Security: JSON that is broken, repeats the key, escapes the token or a key, or has text
    /// after the object, is refused.
    @Test func brokenOrAmbiguousJSONIsRefused() {
        let good = claudeItem()
        let escape = "\\"
        let bad = [
            String(good.dropLast()),
            good + "x",
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","accessToken":"sk-ant-oat01-B","expiresAt":2000000000000}}"#,
            // An escape in the token.
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-"# + escape
                + #"u0041","expiresAt":2000000000000}}"#,
            // An escaped key that spells the wanted key a second time.
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","access"# + escape
                + #"u0054oken":"sk-ant-oat01-B","expiresAt":2000000000000}}"#,
            // An escaped key anywhere, even one Aviary does not want.
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":2000000000000},"x"#
                + escape + #""y":1}"#,
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":2000000000000,"n":{"k"#
                + escape + #"n":1}}}"#,
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":"2000000000000"}}"#,
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":2e12}}"#,
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":-1}}"#,
            #"["claudeAiOauth"]"#,
            "",
            String(repeating: "[", count: 100),
        ]
        for text in bad {
            let fake = FakeHostKeychain()
            fake.item.withLock { $0 = .success(text) }
            #expect(throws: AviaryError.self, "\(text)") { _ = try read(fake) }
        }
        // The same items without the escapes are read, so the escape is what refuses them.
        let plain =
            #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-A","expiresAt":2000000000000},"xy":1}"#
        let fake = FakeHostKeychain()
        fake.item.withLock { $0 = .success(plain) }
        #expect((try? read(fake)) != nil)
    }

    /// Security: a source outside the allow-list is refused before any read.
    @Test func aSourceOutsideTheAllowListIsNeverRead() {
        let fake = FakeHostKeychain()
        fake.item.withLock { $0 = .success(claudeItem()) }
        let others = [
            HostKeychainSource(
                program: "Claude Code", service: "Chrome Safe Storage",
                tokenPath: Self.source.tokenPath, expiresAtPath: Self.source.expiresAtPath),
            HostKeychainSource(
                program: "Claude Code", service: Self.source.service,
                tokenPath: ["claudeAiOauth", "refreshToken"],
                expiresAtPath: Self.source.expiresAtPath),
        ]
        for other in others {
            #expect(throws: AviaryError.self) {
                _ = try links(fake).read(
                    other, tokenPrefix: Self.prefix, slot: "anthropic-link", mode: .mayPrompt)
            }
        }
        #expect(fake.asked.withLock { $0 }.isEmpty)
        #expect(
            HostKeychainSource.allowed(
                service: "Claude Code-credentials", tokenPath: ["claudeAiOauth", "refreshToken"],
                expiresAtPath: ["claudeAiOauth", "expiresAt"]) == nil)
    }

    /// Security: the product reader refuses a service outside the allow-list before the
    /// Keychain call.
    @Test func theProductReaderRefusesAForeignServiceBeforeTheCall() {
        let keychain = FakeCopyMatching()
        for mode in [HostKeychainReadMode.mayPrompt, .withoutPrompt] {
            #expect(throws: HostKeychainReadFailure.refused) {
                _ = try keychain.reader.readItem(service: "Chrome Safe Storage", mode: mode)
            }
        }
        #expect(keychain.queries.isEmpty)
    }

    /// The product query: one generic password of the service and the daemon's user, in the
    /// login keychain, data only. Without a prompt it carries a context that forbids one.
    @Test func theProductQueryForBothModes() throws {
        let base: Set<String> = [
            kSecClass, kSecAttrService, kSecAttrAccount, kSecMatchSearchList, kSecReturnData,
            kSecMatchLimit,
        ].map { $0 as String }.reduce(into: []) { $0.insert($1) }
        for mode in [HostKeychainReadMode.mayPrompt, .withoutPrompt] {
            let keychain = FakeCopyMatching()
            let bytes = try keychain.reader.readItem(service: "Claude Code-credentials", mode: mode)
            #expect(bytes.withBytes { Array($0) } == Array("x".utf8))
            let query = try #require(keychain.queries.first)
            #expect(keychain.queries.count == 1)
            let expected =
                mode == .withoutPrompt ? base.union([kSecUseAuthenticationContext as String]) : base
            #expect(Set(query.keys) == expected)
            #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(query[kSecAttrService as String] as? String == "Claude Code-credentials")
            #expect(query[kSecAttrAccount as String] as? String == "alice")
            #expect(
                (query[kSecMatchSearchList as String] as? [NSString])
                    == ["login-keychain-stand-in"])
            #expect(query[kSecReturnData as String] as? Bool == true)
            #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
            if mode == .withoutPrompt {
                let context = try #require(
                    query[kSecUseAuthenticationContext as String] as? LAContext)
                #expect(context.interactionNotAllowed)
            }
        }
    }

    /// The product reader maps the Keychain's answers: not found, refused (a prompt that was
    /// not allowed included), and no login keychain.
    @Test func theProductReaderMapsTheStatus() {
        let cases: [(OSStatus, HostKeychainReadFailure)] = [
            (errSecItemNotFound, .notFound), (errSecInteractionNotAllowed, .refused),
            (errSecAuthFailed, .refused), (errSecUserCanceled, .refused),
        ]
        for (status, failure) in cases {
            let keychain = FakeCopyMatching()
            keychain.status = status
            #expect(throws: failure) {
                _ = try keychain.reader.readItem(
                    service: "Claude Code-credentials", mode: .withoutPrompt)
            }
        }
        let calls = Mutex(0)
        let noLogin = SecurityHostKeychainReader(
            copyMatching: { _, _ in
                calls.withLock { $0 += 1 }
                return errSecSuccess
            },
            loginKeychain: { nil }, account: { "alice" })
        #expect(throws: HostKeychainReadFailure.refused) {
            _ = try noLogin.readItem(service: "Claude Code-credentials", mode: .mayPrompt)
        }
        #expect(calls.withLock { $0 } == 0)
        #expect(throws: HostKeychainReadFailure.unavailable) {
            _ = try RefusingHostKeychainReader().readItem(
                service: "Claude Code-credentials", mode: .mayPrompt)
        }
    }

    @Test func theMarkerIsRecognisedAndNotPrinted() throws {
        #expect(HostKeychainLink.isMarker(try HostKeychainLink.marker()))
        #expect(!HostKeychainLink.isMarker(try Secret(text: "sk-ant-oat01-ACCESS")))
        let bytes = WipedBytes(copying: Array(refreshMarker.utf8))
        for text in renderings(of: bytes) { #expect(!text.contains(refreshMarker)) }
    }
}
