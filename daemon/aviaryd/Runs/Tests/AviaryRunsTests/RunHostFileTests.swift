import AviaryCredentials
import AviaryImages
import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryRuns

// Stage F, task F2: the run start reads Codex's sign-in file. The file is the boundary, so every
// refusal is a negative test. Every file lives in a temporary home folder; no test reads the
// real `~/.codex`.

@Suite("Run network gateway: the sign-in file of this Mac")
struct RunHostFileTests {
    static let now = Date(timeIntervalSince1970: 1_900_000_000)
    static let refresh = "REFRESH-SECRET-7f3a9c11"
    static let account = "acc0unt-1d-5e9b2c47-aaaa-bbbb-cccccccccccc"
    static let item = AgentDefinition.allowedHostFiles[0]
    static let prefix = "eyJ"

    static func base64url(_ text: String) -> String {
        Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// A JWT with `exp` and the ChatGPT claims, and a signature no one checks.
    static func jwt(exp: TimeInterval = 1_900_864_000, plan: String = "plus") -> String {
        let header = base64url(#"{"alg":"RS256","typ":"JWT"}"#)
        let payload = base64url(
            #"{"exp":\#(Int(exp)),"https://api.openai.com/auth":{"chatgpt_account_id":"claim-\#(account)","chatgpt_plan_type":"\#(plan)"}}"#
        )
        return "\(header).\(payload).SIGNATURE-PART-x9"
    }

    static func file(token: String = jwt(), account: String = account, extra: String = "")
        -> String
    {
        #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"\#(token)","id_token":"\#(jwt())","refresh_token":"\#(refresh)","account_id":"\#(account)"},"last_refresh":"2026-12-01T00:00:00Z"\#(extra)}"#
    }

    /// A temporary home folder with `.codex/auth.json` holding `text` at `mode`.
    final class Home {
        let url: URL
        var codex: URL { url.appendingPathComponent(".codex") }
        var auth: URL { codex.appendingPathComponent("auth.json") }

        init(_ text: String? = RunHostFileTests.file(), mode: Int = 0o600) throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-hostfile-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
            if let text { try write(text, mode: mode) }
        }

        func write(_ text: String, mode: Int = 0o600) throws {
            try Data(text.utf8).write(to: auth)
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: auth.path)
        }

        func reader(owner: uid_t = getuid(), now: Date = RunHostFileTests.now) -> RunHostFile.Reader
        {
            RunHostFile.Reader(home: url.path, owner: owner, now: { now })
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// The error of reading `home`, or a recorded issue when the read passed.
    static func refusal(_ home: Home, owner: uid_t = getuid(), now: Date = now) -> AviaryError? {
        do {
            _ = try home.reader(owner: owner, now: now).read(item, tokenPrefix: prefix)
            Issue.record("the file was read, but it should be refused")
            return nil
        } catch {
            return error
        }
    }

    static func secretText(_ secret: Secret) -> String {
        secret.withBytes { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: The good file

    @Test func aGoodFileGivesTheTokenItsExpiryAndTheAccount() throws {
        let home = try Home()
        let token = try home.reader().read(Self.item, tokenPrefix: Self.prefix)
        #expect(Self.secretText(token.secret) == Self.jwt())
        #expect(token.expiresAt == Date(timeIntervalSince1970: 1_900_864_000))
        #expect(token.account.accountId == Self.account)
        #expect(token.account.claimAccountId == "claim-\(Self.account)")
        #expect(token.account.planType == "plus")
    }

    /// The boundary of the size limit: a file of exactly 64 KiB is read.
    @Test func aFileOfExactly64KiBIsRead() throws {
        let base = Self.file()
        let pad = String(repeating: " ", count: RunHostFile.maximumBytes - base.utf8.count)
        let home = try Home(base + pad)
        #expect(try home.reader().read(Self.item, tokenPrefix: Self.prefix).secret.count > 0)
    }

    /// The boundary of the lifetime: a token with two minutes left is read.
    @Test func aTokenWithTwoMinutesLeftIsRead() throws {
        let home = try Home(Self.file(token: Self.jwt(exp: Self.now.timeIntervalSince1970 + 120)))
        _ = try home.reader().read(Self.item, tokenPrefix: Self.prefix)
    }

    // MARK: Security: refusals

    @Test func aMissingFileSaysTheMacIsNotSignedIn() throws {
        let error = try #require(Self.refusal(try Home(nil)))
        #expect(error.code == .credentialMissing)
        #expect(error.message.contains("codex login"))
    }

    /// Security: a link at the file is not followed, even to a good private file.
    @Test func aLinkAtTheFileIsRefused() throws {
        let home = try Home(nil)
        let target = home.url.appendingPathComponent("elsewhere.json")
        try Data(Self.file().utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: home.auth, withDestinationURL: target)
        let error = try #require(Self.refusal(home))
        #expect(error.message.contains("is a link"))
    }

    /// Security: a link in a folder of the path under home is not followed.
    @Test func aLinkInAParentFolderIsRefused() throws {
        let home = try Home(nil)
        let real = home.url.appendingPathComponent("real-codex")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let target = real.appendingPathComponent("auth.json")
        try Data(Self.file().utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.removeItem(at: home.codex)
        try FileManager.default.createSymbolicLink(at: home.codex, withDestinationURL: real)
        let error = try #require(Self.refusal(home))
        #expect(error.message.contains("is a link"))
    }

    /// Security: a file of another user is refused. The owner a file must have is injected,
    /// since a test cannot chown.
    @Test func aFileOfAnotherOwnerIsRefused() throws {
        let error = try #require(Self.refusal(try Home(), owner: getuid() + 1))
        #expect(error.message.contains("only you can read"))
    }

    /// Security: a file that a group or other user may read or write is refused.
    @Test func aFileOthersMayReadIsRefused() throws {
        for mode in [0o644, 0o640, 0o604, 0o620, 0o602, 0o610] {
            let error = try #require(Self.refusal(try Home(mode: mode)), "mode \(mode)")
            #expect(error.message.contains("only you can read"))
        }
    }

    /// Security: a folder or a FIFO in the file's place is refused, and a FIFO does not hang.
    @Test func somethingThatIsNotAPlainFileIsRefused() throws {
        let folder = try Home(nil)
        try FileManager.default.createDirectory(at: folder.auth, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: folder.auth.path)
        #expect(Self.refusal(folder)?.message.contains("only you can read") == true)
        let fifo = try Home(nil)
        #expect(mkfifo(fifo.auth.path, 0o600) == 0)
        #expect(Self.refusal(fifo)?.message.contains("only you can read") == true)
    }

    /// Security: a file over 64 KiB is refused.
    @Test func aFileOver64KiBIsRefused() throws {
        let base = Self.file()
        let pad = String(repeating: " ", count: RunHostFile.maximumBytes + 1 - base.utf8.count)
        let error = try #require(Self.refusal(try Home(base + pad)))
        #expect(error.message.contains("not in a form"))
    }

    @Test func malformedJSONOrAMissingKeyIsRefused() throws {
        for text in [
            "{", "[]", "", #"{"tokens":{"access_token":"\#(Self.jwt())"}}"#,
            #"{"tokens":{"account_id":"\#(Self.account)","refresh_token":"\#(Self.refresh)"}}"#,
            #"{"tokens":{"access_token":7,"account_id":"\#(Self.account)"}}"#,
            Self.file(account: "bad account with spaces"),
        ] {
            let error = try #require(Self.refusal(try Home(text)), "text \(text)")
            #expect(error.message.contains("not in a form"))
        }
    }

    @Test func aTokenThatIsNotAJWTIsRefused() throws {
        let noExp = Self.base64url(#"{"sub":"x"}"#)
        for token in [
            "eyJonly-one-part", "eyJ.two", "eyJh..sig", "eyJh.!!!notbase64!!!.sig",
            "eyJh.\(Self.base64url("not json")).sig", "eyJh.\(noExp).sig",
            "eyJh.\(Self.base64url(#"{"exp":true}"#)).sig", "eyJa.b.c.d",
        ] {
            let error = try #require(Self.refusal(try Home(Self.file(token: token))), "\(token)")
            #expect(error.message.contains("not in a form"))
        }
        let other = try #require(Self.refusal(try Home(Self.file(token: "sk-other.a.b"))))
        #expect(other.message.contains("kind of token"))
    }

    @Test func anExpiredTokenGivesThePlainMessage() throws {
        for exp in [Self.now.timeIntervalSince1970 - 1, Self.now.timeIntervalSince1970 + 59] {
            let error = try #require(Self.refusal(try Home(Self.file(token: Self.jwt(exp: exp)))))
            #expect(error.code == .credentialMissing)
            #expect(
                error.message
                    == "The Codex sign-in on this Mac has expired. Run `codex login` on the Mac and start again."
            )
        }
    }

    /// Security: an item outside the allow list is refused before any open, even when its
    /// file is there and good.
    @Test func aFileOutsideTheAllowListIsNotOpened() throws {
        let home = try Home()
        let other = AgentDefinition.HostFileItem(
            path: "~/.codex/auth.json", tokenPath: ["tokens", "refresh_token"],
            accountPath: ["tokens", "account_id"])
        #expect(throws: AviaryError.self) {
            _ = try home.reader().read(other, tokenPrefix: "REFRESH")
        }
        #expect(RunHostFile.program(Self.item) != nil)
    }

    /// Security: no error text holds the token, a part of it, the refresh token or the account.
    @Test func noErrorTextHoldsAValueOfTheFile() throws {
        var errors: [AviaryError] = []
        let token = Self.jwt()
        let cases: [(String?, Int, uid_t)] = [
            (nil, 0o600, getuid()),
            (Self.file(), 0o644, getuid()),
            (Self.file(), 0o600, getuid() + 1),
            (Self.file(extra: ", \"x\":"), 0o600, getuid()),
            (Self.file(token: "eyJh.x.\(Self.refresh)"), 0o600, getuid()),
            (Self.file(token: "sk-\(Self.refresh)"), 0o600, getuid()),
            (Self.file(token: Self.jwt(exp: 1)), 0o600, getuid()),
            (Self.file(account: "bad \(Self.account)"), 0o600, getuid()),
            (
                Self.file() + String(repeating: " ", count: RunHostFile.maximumBytes), 0o600,
                getuid()
            ),
        ]
        for (text, mode, owner) in cases {
            if let error = Self.refusal(try Home(text, mode: mode), owner: owner) {
                errors.append(error)
            }
        }
        #expect(errors.count == cases.count)
        let parts = token.split(separator: ".").map(String.init)
        for error in errors {
            let text = "\(error.message) \(error)"
            for value in [token, Self.refresh, Self.account, "SIGNATURE-PART"] + parts {
                #expect(!text.contains(value), "an error holds a value: \(error.code)")
            }
        }
    }

    // MARK: The run start

    static let way = RunAgentCredential.Choice(
        id: "chatgpt-mac", title: "Codex on this Mac", environment: "OPENAI_API_KEY",
        header: "authorization", format: "Bearer {secret}",
        setup: .hostFile(item, tokenPrefix: prefix))

    @Test func theRunStartReadsTheFileForTheMarkerOnly() throws {
        let home = try Home()
        let links = HostKeychainLinks.refusing()
        let resolved = try RunHostKeychain.resolve(
            Self.way, slot: "openai-chatgpt-mac", stored: HostKeychainLink.marker(), links: links,
            files: home.reader())
        #expect(Self.secretText(resolved.secret) == Self.jwt())
        #expect(resolved.expiresAt == Date(timeIntervalSince1970: 1_900_864_000))
        #expect(resolved.account?.accountId == Self.account)
        #expect(Self.way.isLink)
        // Security: a value pasted into the slot is never sent in place of the file's token.
        #expect(throws: AviaryError.self) {
            _ = try RunHostKeychain.resolve(
                Self.way, slot: "openai-chatgpt-mac", stored: Secret(text: "eyJpasted"),
                links: links, files: home.reader())
        }
        // The refresh reads the file again.
        let reread = try #require(
            RunHostKeychain.reader(
                Self.way, slot: "openai-chatgpt-mac", links: links, files: home.reader()))
        #expect(try reread().expiresAt == Date(timeIntervalSince1970: 1_900_864_000))
    }
}
