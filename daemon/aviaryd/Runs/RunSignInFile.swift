import AviaryKit
import Foundation

// Codex with a ChatGPT subscription reads its sign-in from
// `~/.codex/auth.json`. This is the one form of a choice's `signInFile`; the
// definition gives the path. The VM gets a file of the same form that holds no secret: the access
// token is the run's placeholder, which the gateway swaps for the real token on the one
// ChatGPT endpoint; the id token is unsigned and carries only the account id and plan claims,
// which are not secret; there is no refresh token.

public enum RunSignInFile {
    /// Only the agent may read the file.
    public static let mode = "0600"
    /// The `exp` claim of the placeholders: 1 January 2100. The Mac's Codex renews the real
    /// token; the VM's Codex must never try (its renewal host is refused).
    public static let placeholderExpiry: Int64 = 4_102_444_800
    /// The refresh token of the file: plain text, not a token.
    public static let refreshPlaceholder = "aviary-placeholder-no-refresh-token"
    /// The signature part of the unsigned JWTs.
    static let unsignedPart = base64URL(Array("aviary-unsigned".utf8))

    /// The access token the VM sends: `<placeholder>.<payload>.<signature>`, where the payload
    /// holds only the `exp` claim. Its first part is the run's minted placeholder, so the
    /// gateway recognises the whole text as the run's placeholder and nothing else. The parts
    /// use only `A-Z a-z 0-9 - _ .`, and the whole stays within the gateway's 128 bytes for
    /// a placeholder.
    public static func accessPlaceholder(minted: String) -> String {
        let payload = #"{"exp":\#(placeholderExpiry)}"#
        return minted + "." + base64URL(Array(payload.utf8)) + "." + unsignedPart
    }

    /// The file's bytes. `accessToken` is the placeholder of `accessPlaceholder`; `account`
    /// gives the values read from the Mac's file that are not secret. `now` is the file's
    /// `last_refresh`, so the VM's Codex does not try to renew.
    public static func file(
        accessToken: String, account: RunHostFile.Account?, now: Date
    ) -> [UInt8] {
        let accountId = account?.accountId ?? account?.claimAccountId
        var auth: [String: Any] = [:]
        if let id = account?.claimAccountId ?? accountId { auth[RunHostFile.accountClaim] = id }
        if let plan = account?.planType { auth[RunHostFile.planClaim] = plan }
        let idClaims: [String: Any] = [
            "exp": placeholderExpiry, RunHostFile.authClaim: auth,
        ]
        var tokens: [String: Any] = [
            "access_token": accessToken,
            "id_token": unsignedJWT(idClaims),
            "refresh_token": refreshPlaceholder,
        ]
        tokens["account_id"] = accountId ?? NSNull()
        let root: [String: Any] = [
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": NSNull(),
            "tokens": tokens,
            "last_refresh": timestamp(now),
        ]
        let data =
            (try? JSONSerialization.data(
                withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return Array(data)
    }

    /// The home file for the VM, at `path` below the agent's home.
    public static func homeFile(
        path: String, accessToken: String, account: RunHostFile.Account?, now: Date
    ) -> RunHomeFile {
        RunHomeFile(
            path: path, mode: mode,
            data: file(accessToken: accessToken, account: account, now: now))
    }

    /// An unsigned JWT: header `alg: none`, the claims, and a fixed signature part.
    static func unsignedJWT(_ claims: [String: Any]) -> String {
        let header = #"{"alg":"none","typ":"JWT"}"#
        let payload =
            (try? JSONSerialization.data(
                withJSONObject: claims, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return base64URL(Array(header.utf8)) + "." + base64URL(Array(payload)) + "."
            + unsignedPart
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// RFC 3339 in UTC with fractional seconds, as Codex writes `last_refresh`.
    static func timestamp(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        format.timeZone = TimeZone(identifier: "UTC")
        return format.string(from: date)
    }
}
