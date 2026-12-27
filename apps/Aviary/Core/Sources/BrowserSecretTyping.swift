import Foundation

/// Secret typing in the page's own field. The
/// person types in a password or card field of the page; the page gets, per keystroke, a random
/// character of the same class. The real value stays in this value's
/// memory and goes, as the value so far, to the daemon before each keystroke reaches the page
/// (`binding`), which hands it to the run's gateway and does not keep it. Nothing here prints
/// the real value: `description` names only the length.
public struct BrowserSecretTyping: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    /// The host the password is for; empty on a page made in the VM, whose fake is bound
    /// to no site and never handed off.
    public let host: String
    /// The id the gateway binds this field's fake under: each binding for it replaces the one
    /// before, so an older, shorter fake is not swapped. Random, one per typing.
    public let field: String
    private var real: [UInt8] = []
    private var fake: [UInt8] = []
    private let pick: (Int) -> Int

    /// A random number below `n` from the system's cryptographic source.
    public static func securePick(_ n: Int) -> Int {
        var g = SystemRandomNumberGenerator()
        return Int.random(in: 0..<n, using: &g)
    }

    /// A new field id: 32 lower-case hex digits from the cryptographic source.
    public static func newField() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }
            .joined()
    }

    /// `pick(n)` returns a random number below `n`; tests may fix it.
    public init(
        host: String, field: String = BrowserSecretTyping.newField(),
        pick: @escaping (Int) -> Int = BrowserSecretTyping.securePick
    ) {
        self.host = host
        self.field = field
        self.pick = pick
    }

    /// Whether the fake will be bound to a site (not a page made in the VM).
    public var isBound: Bool { !host.isEmpty }
    public var count: Int { real.count }
    /// The fake the page holds.
    public var fakeText: String { String(decoding: fake, as: UTF8.self) }

    /// The shortest value the gateway binds (R24 kept for passwords; Go
    /// `wire.MinBrowserSecretRunes`). A shorter value is never handed off: its fake reaches
    /// the site unchanged.
    public static let minBound = 1

    static let lower = Array("abcdefghijklmnopqrstuvwxyz".utf8)
    static let upper = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    static let digits = Array("0123456789".utf8)
    /// Every printable special character but `"` and `\` (Go `wire.fakeOther`).
    static let others = Array("!#$%&'()*+,-./:;<=>?@[]^_`{|}~".utf8)

    /// The fake character for one real one: a fresh random draw each time.
    func fakeByte(for b: UInt8) -> UInt8 {
        let set: [UInt8]
        switch b {
        case 0x61...0x7A: set = Self.lower
        case 0x41...0x5A: set = Self.upper
        case 0x30...0x39: set = Self.digits
        default: set = Self.others
        }
        return set[pick(set.count)]
    }

    /// Takes typed or pasted text and returns the fake text to send to the page, or nil when
    /// the text holds a character a password cannot (only printable ASCII is taken, as the
    /// gateway's secret is). Nothing is kept from a refused text.
    public mutating func type(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        var out: [UInt8] = []
        for b in bytes {
            let f = fakeByte(for: b)
            real.append(b)
            fake.append(f)
            out.append(f)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Removes the last character; false when there was none.
    @discardableResult
    public mutating func backspace() -> Bool {
        guard !real.isEmpty else { return false }
        real[real.count - 1] = 0
        real.removeLast()
        fake.removeLast()
        return true
    }

    /// The binding of the value so far, for the daemon: the fake the page will hold and the
    /// real value. Nil when it is shorter than `minBound` or on a page made in the VM.
    public func binding() -> (fake: String, secret: String)? {
        guard isBound, real.count >= Self.minBound else { return nil }
        return (fakeText, String(decoding: real, as: UTF8.self))
    }

    /// Overwrites the real value and forgets the fake.
    public mutating func zero() {
        real.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        real.removeAll()
        fake.removeAll()
    }

    /// For tests: whether no real byte is held.
    public var isZeroed: Bool { real.isEmpty }

    /// A whole fake for a password given at once (the HTTP sign-in sheet).
    public static func fake(
        for password: String,
        pick: @escaping (Int) -> Int = {
            BrowserSecretTyping.securePick($0)
        }
    ) -> String? {
        var typing = BrowserSecretTyping(host: "-", field: "-", pick: pick)
        let out = typing.type(password)
        typing.zero()
        return out
    }

    public var description: String { "BrowserSecretTyping(\(real.count) characters)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["count": real.count]) }
}
