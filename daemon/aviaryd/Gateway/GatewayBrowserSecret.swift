import AviaryCredentials
import AviaryKit
import Foundation

/// The body of `set-browser-secret` (Go `wire.SetBrowserSecret`):
/// the fake the VM's page holds for one typed password, and the real value the injector puts in
/// its place on requests to the bound site. It never prints the secret.
public struct GatewayBrowserSecret: Sendable, CustomStringConvertible {
    /// `run-<run id>`, `project-<16 hex>` or `all`.
    public var scope: String
    /// The host the person typed on. The site is computed
    /// in the gateway only, so the daemon sends the host and the injector binds the fake to its
    /// registrable domain.
    public var site: String
    public var fake: String
    public var secret: Secret
    /// The user name typed with an HTTP sign-in password; empty for a page's password.
    public var user: String
    /// A fake of the HTTP sign-in sheet: the injector swaps it only inside
    /// `Authorization: Basic` with `user`, and never in a body.
    public var basic: Bool
    /// The page field the password is typed into, one keystroke at a time:
    /// the injector replaces the field's earlier fake with this one. Empty for a whole value.
    public var field: String
    /// Removes the fake of `field` (it became shorter than `minSecretBytes`). The frame then
    /// carries no fake and no secret; `secret` is not sent.
    public var drop: Bool

    public init(
        scope: String, site: String, fake: String, secret: Secret, user: String = "",
        basic: Bool = false, field: String = "", drop: Bool = false
    ) {
        self.scope = scope
        self.site = site
        self.fake = fake
        self.secret = secret
        self.user = user
        self.basic = basic
        self.field = field
        self.drop = drop
    }

    public var description: String { "GatewayBrowserSecret(scope: \(scope), site: \(site))" }

    /// The shortest password the swap takes (Go `wire.MinBrowserSecretRunes`).
    public static let minSecretBytes = 8
    /// The longest field id (Go `wire.MaxBrowserFieldBytes`).
    public static let maxFieldBytes = 64

    /// Go `checkField`: 1 to 64 bytes of `a-z`, `0-9` and `-`.
    public static func isField(_ f: String) -> Bool {
        !f.isEmpty && f.utf8.count <= maxFieldBytes
            && f.utf8.allSatisfy {
                (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D
            }
    }

    /// The checks of the frame, for a caller before it keeps anything.
    public static func validate(_ item: GatewayBrowserSecret) throws(GatewayWireError) {
        try check(item)
    }

    /// The checks of Go `SetBrowserSecret.Validate`. No error names the fake or the secret.
    static func check(_ item: GatewayBrowserSecret) throws(GatewayWireError) {
        let scope = item.scope
        let scopeOK =
            scope == "all"
            || (scope.hasPrefix("run-") && scope.count > 4
                && scope.utf8.count <= GatewayWire.maxIdentifierBytes
                && Check.isIdentifier(scope))
            || (scope.hasPrefix("project-") && scope.utf8.count == 24
                && scope.dropFirst(8).allSatisfy { $0.isHexDigit && !$0.isUppercase })
        guard scopeOK else { throw GatewayWireError(.invalid, "scope: not a scope id") }
        try Check.host("site", item.site, required: true)
        if !item.field.isEmpty || item.drop {
            guard isField(item.field), !item.basic, item.user.isEmpty else {
                throw GatewayWireError(.invalid, "field: not a field id, or on an HTTP sign-in")
            }
        }
        if item.drop {
            guard item.fake.isEmpty else { throw GatewayWireError(.invalid, "drop: with a fake") }
            return
        }
        // A field binding takes any length (Go `SetBrowserSecret.Validate`).
        guard item.secret.count >= minSecretBytes || !item.field.isEmpty else {
            throw GatewayWireError(.invalid, "secret: shorter than \(minSecretBytes) characters")
        }
        guard item.secret.count <= GatewayWire.maxCredentialBytes else {
            throw GatewayWireError(.invalid, "secret: longer than 16384 bytes")
        }
        let sameShape = item.secret.withBytes { real -> Bool in
            BrowserSecretFake.matches(fake: Array(item.fake.utf8), real: Array(real))
        }
        guard sameShape else {
            throw GatewayWireError(.invalid, "fake: not the shape of the secret")
        }
        // Go `SetBrowserSecret.Validate`: a Basic user holds no colon (RFC 7617) and no
        // control character; a page's password has no user.
        let userOK =
            item.user.utf8.count <= GatewayWire.maxCredentialBytes && !item.user.contains(":")
            && !item.user.unicodeScalars.contains {
                $0.value < 0x20 || $0.value == 0x7F || (0x80..<0xA0).contains($0.value)
                    || $0.value == 0x2028 || $0.value == 0x2029
            }
        guard userOK, item.basic || item.user.isEmpty else {
            throw GatewayWireError(.invalid, "user: too long, a colon, or a control character")
        }
    }
}

/// The fake: the same length and kinds as the real value; lower-case for
/// lower-case, upper-case for upper-case, digit for digit, one of `others` for every other
/// character. Real values are printable ASCII (`Secret`), so one byte is one character.
public enum BrowserSecretFake {
    /// The same set as Go `wire.fakeOther`: every printable special character except `"`
    /// and `\`, which a JSON body would escape.
    public static let others: [UInt8] = Array("!#$%&'()*+,-./:;<=>?@[]^_`{|}~".utf8)

    /// The kind of one byte: 0 lower, 1 upper, 2 digit, 3 other.
    static func kind(_ b: UInt8) -> Int {
        switch b {
        case 0x61...0x7a: 0
        case 0x41...0x5a: 1
        case 0x30...0x39: 2
        default: 3
        }
    }

    /// Whether `fake` has the shape of `real`.
    public static func matches(fake: [UInt8], real: [UInt8]) -> Bool {
        // As Go `CheckFakeShape`: a fake equal to its secret is refused.
        guard fake.count == real.count, !fake.isEmpty, fake != real else { return false }
        for (f, r) in zip(fake, real) {
            let k = kind(r)
            if k == 3 {
                guard others.contains(f) else { return false }
            } else if kind(f) != k {
                return false
            }
        }
        return true
    }
}

/// The hosts and scopes of secret typing on the daemon's side.
public enum BrowserSecretHosts {
    /// The run scope: `run-` and the run's ULID in lower case. A run id
    /// (`run_<ULID>`) becomes a scope id this way, since its form is `[a-z0-9-]`.
    public static func runScope(_ id: RunID) -> String {
        "run-" + id.rawValue.dropFirst(RunIDPrefix.prefix.count).lowercased()
    }

    /// The daemon's side of the address check, for the host alone: `localhost`, `*.localhost`, and
    /// every IP
    /// literal that is not a public address: loopback in any form `inet_aton` takes
    /// (`127.1`, `0`, hex), unspecified, private, shared, link-local, IPv4-mapped IPv6 of these,
    /// `::1`, unique-local and link-local IPv6. That covers the guest's own addresses and the
    /// gateway's. The app also checks `file:`, `data:` and `blob:` pages, which have no host.
    public static func isMadeInVM(_ raw: String) -> Bool {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") { return true }
        var v4 = in_addr()
        if inet_aton(host, &v4) != 0 {
            return !isPublic(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF {
                let v = b[12..<16].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                return !isPublic(v)
            }
            if b.allSatisfy({ $0 == 0 }) || (b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1) {
                return true
            }
            return (b[0] & 0xFE) == 0xFC || (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)
        }
        return false
    }

    /// Whether an IPv4 address (host order) is public: not 0/8, 10/8, 100.64/10, 127/8,
    /// 169.254/16, 172.16/12, 192.168/16 or 224/3.
    static func isPublic(_ a: UInt32) -> Bool {
        let blocked: [(UInt32, UInt32)] = [
            (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8),
            (0xA9FE_0000, 16), (0xAC10_0000, 12), (0xC0A8_0000, 16), (0xE000_0000, 3),
        ]
        return !blocked.contains { net, bits in a >> (32 - bits) == net >> (32 - bits) }
    }
}
