import AviaryCredentials
import AviaryKit
import Foundation

/// The scope ids: `run-<id>`, `project-<16 hex>` or `all`.
public enum BrowserScopeID {
    public static func isValid(_ scope: String) -> Bool {
        scope == "all"
            || (scope.hasPrefix("run-") && scope.count > 4
                && scope.utf8.count <= GatewayWire.maxIdentifierBytes && Check.isIdentifier(scope))
            || (scope.hasPrefix("project-") && scope.utf8.count == 24
                && scope.dropFirst(8).allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }
}

/// One cookie of a scope (Go `wire.BrowserCookie`). `value`
/// is the real value; nil in a `browser-cookies` frame removes the placeholder from
/// av-injector. It never prints the value.
public struct GatewayBrowserCookie: Sendable, CustomStringConvertible {
    public var site: String
    public var host: String
    public var name: String
    public var placeholder: String
    public var value: Secret?
    public var attrs: String

    public init(
        site: String, host: String, name: String, placeholder: String, value: Secret?,
        attrs: String
    ) {
        self.site = site
        self.host = host
        self.name = name
        self.placeholder = placeholder
        self.value = value
        self.attrs = attrs
    }

    public var description: String { "GatewayBrowserCookie(site: \(site), name: \(name))" }

    /// Go `wire.MinCookieValueBytes`, `MaxCookieValueBytes`, `MaxCookieNameBytes`,
    /// `MaxCookieAttrsBytes`.
    public static let minValueBytes = 8
    public static let maxValueBytes = 8192
    public static let maxNameBytes = 256
    public static let maxAttrsBytes = 2048

    /// `avs_` and 32 characters from `[A-Za-z0-9]`.
    public static func isPlaceholder(_ text: String) -> Bool {
        let b = Array(text.utf8)
        guard b.count == 36, b.starts(with: Array("avs_".utf8)) else { return false }
        return b[4...].allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
        }
    }

    /// The checks of Go `BrowserCookie.check`. No error names the value.
    static func check(_ c: GatewayBrowserCookie, removal: Bool) throws(GatewayWireError) {
        try Check.host("site", c.site, required: true)
        try Check.host("host", c.host, required: true)
        let nameOK =
            !c.name.isEmpty && c.name.utf8.count <= maxNameBytes
            && c.name.utf8.allSatisfy {
                $0 > 0x20 && $0 <= 0x7E && $0 != 0x3B && $0 != 0x3D && $0 != 0x2C
            }
        guard nameOK else { throw GatewayWireError(.invalid, "name: not in the allowed form") }
        guard isPlaceholder(c.placeholder) else {
            throw GatewayWireError(.invalid, "placeholder: not in the allowed form")
        }
        try Check.text("attrs", c.attrs, maxAttrsBytes, required: false)
        guard let value = c.value else {
            if removal { return }
            throw GatewayWireError(.invalid, "value: empty")
        }
        let valueOK = value.withBytes { raw -> Bool in
            raw.count >= minValueBytes && raw.count <= maxValueBytes
                && raw.allSatisfy { $0 >= 0x20 && $0 <= 0x7E && $0 != 0x3B }
        }
        guard valueOK else {
            throw GatewayWireError(.invalid, "value: outside the cookie value form")
        }
        let same = value.withBytes { Array($0) == Array(c.placeholder.utf8) }
        guard !same else { throw GatewayWireError(.invalid, "value: equals the placeholder") }
    }
}

/// The body of `browser-cookies` (Go `wire.BrowserCookies`): cookies of `scope` for
/// av-injector. With `run` set, `scope` is the run's scope and the cookie swap is on.
public struct GatewayBrowserCookies: Sendable {
    public var scope: String
    public var run: Bool
    public var items: [GatewayBrowserCookie]

    public init(scope: String, run: Bool, items: [GatewayBrowserCookie]) {
        self.scope = scope
        self.run = run
        self.items = items
    }

    /// Go `wire.MaxBrowserCookies`.
    public static let maxItems = 512

    static func check(_ frame: GatewayBrowserCookies) throws(GatewayWireError) {
        guard BrowserScopeID.isValid(frame.scope) else {
            throw GatewayWireError(.invalid, "scope: not a scope id")
        }
        guard frame.items.count <= maxItems else {
            throw GatewayWireError(.invalid, "items: more than \(maxItems)")
        }
        var seen = Set<String>()
        for item in frame.items {
            try GatewayBrowserCookie.check(item, removal: true)
            guard seen.insert(item.placeholder).inserted else {
                throw GatewayWireError(.invalid, "items: a placeholder twice")
            }
        }
    }
}

/// The body of `clear-browser-scope` (Go `wire.ClearBrowserScope`): drops
/// every cookie and password fake of `scope` from av-injector, or only those of `sites` (hosts;
/// the injector compares their registrable domains). The swap stays on.
public struct GatewayBrowserClear: Sendable, Equatable {
    public var scope: String
    public var sites: [String]

    public init(scope: String, sites: [String] = []) {
        self.scope = scope
        self.sites = sites
    }

    static func check(_ frame: GatewayBrowserClear) throws(GatewayWireError) {
        guard BrowserScopeID.isValid(frame.scope) else {
            throw GatewayWireError(.invalid, "scope: not a scope id")
        }
        guard frame.sites.count <= GatewayBrowserCookies.maxItems else {
            throw GatewayWireError(.invalid, "sites: more than \(GatewayBrowserCookies.maxItems)")
        }
        for site in frame.sites {
            try Check.host("sites", site, required: true)
        }
    }
}

/// The record `browser-cookie-seen` (Go `wire.BrowserCookieSeen`): a site set a cookie and the
/// VM got the placeholder. The value goes to the scope's encrypted store only.
public struct GatewayBrowserCookieSeen: Sendable, Equatable, CustomStringConvertible {
    public var scope: String
    public var cookie: GatewayBrowserCookie

    public init(scope: String, cookie: GatewayBrowserCookie) {
        self.scope = scope
        self.cookie = cookie
    }

    public var description: String {
        "GatewayBrowserCookieSeen(scope: \(scope), site: \(cookie.site), name: \(cookie.name))"
    }

    public static func == (a: Self, b: Self) -> Bool {
        let values: Bool
        switch (a.cookie.value, b.cookie.value) {
        case (nil, nil): values = true
        case (let x?, let y?): values = x.constantTimeEquals(y)
        default: values = false
        }
        return a.scope == b.scope && a.cookie.site == b.cookie.site
            && a.cookie.host == b.cookie.host && a.cookie.name == b.cookie.name
            && a.cookie.placeholder == b.cookie.placeholder && a.cookie.attrs == b.cookie.attrs
            && values
    }

    /// Decodes the body; the value's bytes are zeroed once they are in a `Secret`.
    static func decode(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayBrowserCookieSeen {
        var scope = ""
        var c = GatewayBrowserCookie(
            site: "", host: "", name: "", placeholder: "", value: nil, attrs: "")
        var value: [UInt8] = []
        defer { zero(&value) }
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "scope": scope = try r.string(path)
            case "site": c.site = try r.string(path)
            case "host": c.host = try r.string(path)
            case "name": c.name = try r.string(path)
            case "placeholder": c.placeholder = try r.string(path)
            case "value":
                zero(&value)
                value = try r.secretBytes(path)
            case "attrs": c.attrs = try r.string(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        guard BrowserScopeID.isValid(scope) else {
            throw GatewayWireError(.invalid, "scope: not a scope id")
        }
        if !value.isEmpty {
            guard let secret = try? Secret(bytes: value) else {
                throw GatewayWireError(.invalid, "value: outside the cookie value form")
            }
            c.value = secret
        }
        // A record with no value is a removal: the site deleted or expired the cookie of the
        // placeholder.
        try GatewayBrowserCookie.check(c, removal: c.value == nil)
        return GatewayBrowserCookieSeen(scope: scope, cookie: c)
    }

    static func zero(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeMutableBytes { raw in
            _ = memset_s(raw.baseAddress, raw.count, 0, raw.count)
        }
    }
}
