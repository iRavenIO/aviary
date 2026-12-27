import AviaryCredentials
import AviaryGateway
import AviaryKit
import CryptoKit
import Foundation
import Security
import Synchronization

// Browser data scopes. A scope keeps
// the real values of the cookies sites set and the Chromium profile the guest packs at the
// run's stop, both encrypted on the Mac with the browser data key and kept out of backups. The
// profile can hold real secrets the gateway never saw (cookies set by scripts, values under 8
// bytes, tokens in Local Storage), so it is treated like the cookie file.

/// The person's choice of where a run's sign-ins live.
public enum BrowserScopeChoice: String, Sendable, Equatable, CaseIterable, Codable {
    /// Only this run; gone with the run.
    case run
    /// Every run of this project.
    case project
    /// Every run of every project.
    case all
}

/// The scope ids.
public enum BrowserScopes {
    /// `project-<16 hex>`: the first 16 hex of the SHA-256 of
    /// the project's id and its folder's identity (volume and inode), not of its path. The
    /// volume is named by its UUID, which a restart of the Mac does not change; the device number
    /// stands in for a volume without one. The id
    /// alone is made from the path, so a folder deleted and made again at the
    /// same path keeps the id; its new inode gives it a new, empty scope.
    public static func project(
        id: String, volumeUUID: String? = nil, volumeID: UInt64, fileID: UInt64
    ) -> String {
        let volume = volumeUUID ?? "\(volumeID)"
        let digest = SHA256.hash(data: Data("\(id)\u{0}\(volume):\(fileID)".utf8))
        return "project-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The scope a run uses for a choice. `projectScope` is `project(id:volumeID:fileID:)` of
    /// the run's project.
    public static func id(_ choice: BrowserScopeChoice, run: RunID, projectScope: String)
        -> String
    {
        switch choice {
        case .run: BrowserSecretHosts.runScope(run)
        case .project: projectScope
        case .all: "all"
        }
    }

    /// Whether a run whose project has `projectScope` may use `scope`: its own run scope, its
    /// project's scope or `all`. A run of another project never gets this project's scope.
    public static func mayUse(_ scope: String, run: RunID, projectScope: String) -> Bool {
        scope == "all" || scope == BrowserSecretHosts.runScope(run) || scope == projectScope
    }
}

/// Where the cookie file's key lives: the Keychain item `com.iraven.aviary.browser.key`.
public protocol BrowserDataKeyStoring: Sendable {
    /// The key; made and kept on the first call when `create` is set. Nil when there is none.
    func key(create: Bool) throws(AviaryError) -> SymmetricKey?
}

/// The real key store: one generic password, not synchronised, this device only.
public struct KeychainBrowserDataKeyStore: BrowserDataKeyStoring {
    public static let realService = "com.iraven.aviary.browser.key"
    let service: String

    public init(scope: KeychainScope) {
        service = scope.isReal ? Self.realService : scope.servicePrefix + "browser.key"
    }

    // The item stays in the login keychain, like every other Aviary item; the
    // data-protection keychain needs an access group entitlement aviaryd does not have.

    public func key(create: Bool) throws(AviaryError) -> SymmetricKey? {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound else {
            throw AviaryError(
                .internal, message: "The browser data key could not be read (\(status)).")
        }
        guard create else { return nil }
        let key = SymmetricKey(size: .bits256)
        q.removeValue(forKey: kSecReturnData as String)
        q.removeValue(forKey: kSecMatchLimit as String)
        q[kSecAttrLabel as String] = "Aviary browser data key"
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let added = SecItemAdd(q as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw AviaryError(
                .internal, message: "The Keychain did not keep the browser data key (\(added)).")
        }
        return key
    }
}

/// A key in memory, for tests.
public final class MemoryBrowserDataKeyStore: BrowserDataKeyStoring {
    private let held = Mutex<SymmetricKey?>(nil)

    public init(key: SymmetricKey? = nil) { held.withLock { $0 = key } }

    public func key(create: Bool) throws(AviaryError) -> SymmetricKey? {
        held.withLock { key in
            if key == nil, create { key = SymmetricKey(size: .bits256) }
            return key
        }
    }
}

/// One kept sign-in of Settings > Browser: a site of a scope, without any value.
public struct BrowserSignIn: Sendable, Equatable {
    public var scope: String
    public var site: String
    public var cookies: Int
    public var passwords: Int
    /// When the scope's data last changed.
    public var lastUsed: Date?
}

/// The browser data of every scope under `<data root>/browser/`.
public final class BrowserData: Sendable {
    /// The most cookies one scope keeps; av-injector's own limit.
    public static let maxCookies = 20_000
    /// The most cookie value bytes one scope keeps, 8 MiB.
    public static let maxScopeValueBytes = 8 << 20
    /// The largest profile kept, as the guest's restore limit (2 GiB).
    public static let maxProfileBytes: Int64 = 2 << 30
    /// The guest's limit of profile entries.
    public static let maxProfileEntries = 200_000
    /// The plain bytes of one sealed chunk of the kept profile.
    static let profileChunkBytes = 1 << 20

    public let root: URL
    private let keys: any BrowserDataKeyStoring
    private let secrets: any BrowserSecretStoring
    private let now: @Sendable () -> Date
    /// Every file change holds this lock. Its value is the generation of each scope: a clear
    /// raises it, so a run that started before the clear keeps nothing more.
    private let lock = Mutex<[String: UInt64]>([:])

    public init(
        root: URL, keys: any BrowserDataKeyStoring, secrets: any BrowserSecretStoring,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.keys = keys
        self.secrets = secrets
        self.now = now
    }

    private func folder(_ scope: String) throws(AviaryError) -> URL {
        guard BrowserScopeID.isValid(scope) else {
            throw AviaryError(.invalidState, message: "Not a browser data scope.")
        }
        return root.appendingPathComponent(scope, isDirectory: true)
    }

    private func cookieFile(_ scope: String) throws(AviaryError) -> URL {
        try folder(scope).appendingPathComponent("cookies.json.enc")
    }

    private func profileFile(_ scope: String) throws(AviaryError) -> URL {
        try folder(scope).appendingPathComponent("profile.tar.enc")
    }

    /// Makes a folder of browser data: owner only, and out of Time Machine.
    private static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try u.setResourceValues(values)
    }

    /// Makes a scope's folder under a data root that is itself kept out of backups (the
    /// whole `<data root>/browser` folder, whatever created it first).
    private func prepare(_ dir: URL) throws {
        try Self.makeFolder(root)
        try Self.makeFolder(dir)
    }

    /// Removes the temporary files a stop in the middle of a save left behind: sealed
    /// profile copies in the data root and cookie copies in the scope folders. Run at the
    /// daemon's start, before any run.
    public func removeLeftovers() {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let url = root.appendingPathComponent(name)
            if name.hasPrefix(".profile-") {
                try? files.removeItem(at: url)
            } else if BrowserScopeID.isValid(name),
                let inner = try? files.contentsOfDirectory(atPath: url.path)
            {
                for file in inner where file.hasPrefix(".cookies.") {
                    try? files.removeItem(at: url.appendingPathComponent(file))
                }
            }
        }
    }

    /// Whether a scope keeps a profile.
    public func hasProfile(_ scope: String) throws(AviaryError) -> Bool {
        FileManager.default.fileExists(atPath: try profileFile(scope).path)
    }

    /// The scope's generation now. A run reads it at its start and passes it to `keep` and
    /// `keepProfile`; after a clear of the scope both refuse.
    public func generation(_ scope: String) -> UInt64 {
        lock.withLock { $0[scope, default: 0] }
    }

    private static func stale() -> AviaryError {
        AviaryError(
            .invalidState, message: "The scope was cleared during the run; nothing was kept.")
    }

    // MARK: Cookies

    /// The plain form of one cookie inside the encrypted file. The value is base64 in the JSON.
    private struct Stored: Codable {
        var site: String
        var host: String
        var name: String
        var placeholder: String
        var value: Data
        var attrs: String
        /// When the cookie expires; nil for a session cookie, which stays until the scope is
        /// cleared. Session cookies are kept: they are what keeps most sign-ins.
        var expires: Date?
    }

    private static func zero(_ list: inout [Stored]) {
        for i in list.indices { list[i].value.resetBytes(in: 0..<list[i].value.count) }
    }

    /// The additional data of the cookie file: the file opens only in its own scope.
    private static func cookieAAD(_ scope: String) -> Data {
        Data("aviary-browser-cookies-v1\u{0}\(scope)".utf8)
    }

    /// Reads and decrypts a scope's cookies. No file: none. A file that does not open (no key,
    /// another key, another scope, changed bytes) throws and names no value.
    public func cookies(_ scope: String) throws(AviaryError) -> [GatewayBrowserCookie] {
        try lock.withLock { _ throws(AviaryError) in
            var list = try load(scope)
            defer { Self.zero(&list) }
            return list.compactMap { s in
                guard let value = try? Secret(bytes: [UInt8](s.value)) else { return nil }
                return GatewayBrowserCookie(
                    site: s.site, host: s.host, name: s.name, placeholder: s.placeholder,
                    value: value, attrs: s.attrs)
            }
        }
    }

    /// The scope's cookies; expired ones are left out. The caller holds the lock.
    private func load(_ scope: String) throws(AviaryError) -> [Stored] {
        let file = try cookieFile(scope)
        guard let sealed = try? Data(contentsOf: file) else { return [] }
        guard let key = try keys.key(create: false) else {
            throw AviaryError(.invalidState, message: "The browser data key is missing.")
        }
        do {
            var plain = try AES.GCM.open(
                AES.GCM.SealedBox(combined: sealed), using: key,
                authenticating: Self.cookieAAD(scope))
            defer { plain.resetBytes(in: 0..<plain.count) }
            var list = try JSONDecoder().decode([Stored].self, from: plain)
            let time = now()
            for i in list.indices where (list[i].expires.map { $0 <= time } ?? false) {
                list[i].value.resetBytes(in: 0..<list[i].value.count)
            }
            list.removeAll { $0.expires.map { $0 <= time } ?? false }
            return list
        } catch {
            throw AviaryError(
                .invalidState, message: "The browser cookie file could not be opened.")
        }
    }

    /// Seals and writes a scope's cookies. The caller holds the lock.
    private func store(_ list: [Stored], _ scope: String) throws(AviaryError) {
        let dir = try folder(scope)
        let file = try cookieFile(scope)
        guard let key = try keys.key(create: true) else {
            throw AviaryError(.internal, message: "The browser data key could not be made.")
        }
        let temp = dir.appendingPathComponent(".cookies.\(UUID().uuidString)")
        do {
            try prepare(dir)
            var plain = try JSONEncoder().encode(list)
            defer { plain.resetBytes(in: 0..<plain.count) }
            guard
                let sealed = try AES.GCM.seal(
                    plain, using: key, authenticating: Self.cookieAAD(scope)
                ).combined
            else {
                throw AviaryError(.internal, message: "The browser cookies could not be sealed.")
            }
            guard
                FileManager.default.createFile(
                    atPath: temp.path, contents: sealed, attributes: [.posixPermissions: 0o600])
            else {
                throw AviaryError(.internal, message: "The browser cookies could not be written.")
            }
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
        } catch let error as AviaryError {
            try? FileManager.default.removeItem(at: temp)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw AviaryError(.internal, message: "The browser cookies could not be written.")
        }
    }

    /// When a cookie with `attrs` expires: `Max-Age` wins over `Expires` (RFC 6265, 5.3).
    static func expiry(_ attrs: String, now: Date) -> Date? {
        var expires: Date?
        for part in attrs.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let name = pair.first?.lowercased(), pair.count == 2 else { continue }
            switch name {
            case "max-age":
                if let n = Int64(pair[1]) { return now.addingTimeInterval(Double(n)) }
                if pair[1].hasPrefix("-") { return now }
            case "expires":
                expires = parseHTTPDate(pair[1])
            default: continue
            }
        }
        return expires
    }

    private static func parseHTTPDate(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz", "EEE, dd-MMM-yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy",
        ] {
            f.dateFormat = format
            if let d = f.date(from: text) { return d }
        }
        return nil
    }

    /// Keeps a cookie a site set (`browser-cookie-seen`): it replaces the item of the same
    /// placeholder (av-injector keeps one placeholder per site, name, domain and path). A record with no value, or one already expired, removes the item. The
    /// record's scope must be the run's own, and the scope not cleared since `generation`.
    public func keep(
        _ seen: GatewayBrowserCookieSeen, runScope: String, generation: UInt64
    ) throws(AviaryError) {
        guard seen.scope == runScope else {
            throw AviaryError(.invalidState, message: "A cookie of another scope was refused.")
        }
        try lock.withLock { gens throws(AviaryError) in
            guard gens[runScope, default: 0] == generation else { throw Self.stale() }
            var list = try load(runScope)
            defer { Self.zero(&list) }
            let c = seen.cookie
            let before = list.count
            if let i = list.firstIndex(where: { $0.placeholder == c.placeholder }) {
                list[i].value.resetBytes(in: 0..<list[i].value.count)
            }
            list.removeAll { $0.placeholder == c.placeholder }
            let time = now()
            let expires = Self.expiry(c.attrs, now: time)
            guard let value = c.value, expires.map { $0 > time } ?? true else {
                if list.count != before { try store(list, runScope) }
                return
            }
            let used = list.reduce(0) { $0 + $1.value.count }
            guard list.count < Self.maxCookies,
                used + value.withBytes({ $0.count }) <= Self.maxScopeValueBytes
            else {
                throw AviaryError(.invalidState, message: "This scope keeps too many cookies.")
            }
            list.append(
                Stored(
                    site: c.site, host: c.host, name: c.name, placeholder: c.placeholder,
                    value: value.withBytes { Data($0) }, attrs: c.attrs, expires: expires))
            try store(list, runScope)
        }
    }

    /// The `browser-cookies` frames that hand a scope's cookies to av-injector at a run's start;
    /// the first has `run` set, so the swap is on even for a scope with no cookies yet.
    public func startFrames(scope: String) throws(AviaryError) -> [GatewayBrowserCookies] {
        let all = try cookies(scope)
        var frames: [GatewayBrowserCookies] = []
        var start = 0
        repeat {
            let part = Array(all[start..<min(start + GatewayBrowserCookies.maxItems, all.count)])
            frames.append(GatewayBrowserCookies(scope: scope, run: frames.isEmpty, items: part))
            start += GatewayBrowserCookies.maxItems
        } while start < all.count
        return frames
    }

    // MARK: Profile

    /// The first bytes of a kept profile file.
    static let profileMagic = Data("AVBPROF1".utf8)

    /// The additional data of one sealed chunk: the scope, the chunk's place and whether it is
    /// the last, so chunks cannot move between scopes or places and the file cannot be cut.
    static func profileAAD(_ scope: String, index: UInt64, last: Bool) -> Data {
        var d = Data("aviary-browser-profile-v1\u{0}\(scope)\u{0}".utf8)
        withUnsafeBytes(of: index.bigEndian) { d.append(contentsOf: $0) }
        d.append(last ? 1 : 0)
        return d
    }

    /// Keeps a profile tar the guest sent at stop: checked, then sealed in
    /// chunks with the browser data key; the last run to stop wins. A tar that is too large,
    /// cut, names a path outside the allow list, or comes from a run that started before the
    /// scope was cleared is refused, and the kept one stays.
    public func keepProfile(
        _ tar: URL, scope: String, generation: UInt64
    ) throws(AviaryError) {
        guard self.generation(scope) == generation else { throw Self.stale() }
        try ProfileTar.check(tar)
        let dir = try folder(scope)
        let target = try profileFile(scope)
        guard let key = try keys.key(create: true) else {
            throw AviaryError(.internal, message: "The browser data key could not be made.")
        }
        let temp = root.appendingPathComponent(".profile-\(UUID().uuidString).enc")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try Self.makeFolder(root)
            try Self.seal(tar, into: temp, key: key, scope: scope)
        } catch {
            throw AviaryError(.internal, message: "The browser profile could not be kept.")
        }
        try lock.withLock { gens throws(AviaryError) in
            guard gens[scope, default: 0] == generation else { throw Self.stale() }
            do {
                try prepare(dir)
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } catch {
                throw AviaryError(.internal, message: "The browser profile could not be kept.")
            }
        }
    }

    private static func seal(_ tar: URL, into out: URL, key: SymmetricKey, scope: String) throws {
        guard
            FileManager.default.createFile(
                atPath: out.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw AviaryError(.internal, message: "no file") }
        let input = try FileHandle(forReadingFrom: tar)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: out)
        defer { try? output.close() }
        try output.write(contentsOf: profileMagic)
        var index: UInt64 = 0
        while true {
            var chunk = try input.read(upToCount: profileChunkBytes) ?? Data()
            defer { chunk.resetBytes(in: 0..<chunk.count) }
            let last = chunk.isEmpty
            guard
                let sealed = try AES.GCM.seal(
                    chunk, using: key, authenticating: profileAAD(scope, index: index, last: last)
                ).combined
            else { throw AviaryError(.internal, message: "not sealed") }
            var header = Data([last ? 1 : 0])
            withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { header.append(contentsOf: $0) }
            try output.write(contentsOf: header + sealed)
            if last { return }
            index += 1
        }
    }

    /// Opens a scope's kept profile for the restore, or nil when it keeps none. The reader
    /// gives the plain tar chunk by chunk and throws on a changed, moved or cut file.
    public func openProfile(_ scope: String) throws(AviaryError) -> BrowserProfileReader? {
        let file = try profileFile(scope)
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        guard let key = try keys.key(create: false) else {
            try? handle.close()
            throw AviaryError(.invalidState, message: "The browser data key is missing.")
        }
        return try BrowserProfileReader(handle: handle, key: key, scope: scope)
    }

    // MARK: Removal and listing

    /// Clears a scope: its cookie file, its profile and its Keychain passwords, and raises its
    /// generation so a run of it keeps nothing more. Returns the placeholders removed, read
    /// under the same lock, so a running injector can drop them too.
    @discardableResult
    public func remove(scope: String) throws(AviaryError) -> [GatewayBrowserCookie] {
        let dir = try folder(scope)
        return try lock.withLock { gens throws(AviaryError) in
            gens[scope, default: 0] += 1
            var list = (try? load(scope)) ?? []
            defer { Self.zero(&list) }
            try secrets.delete(scope: scope)
            if (try? FileManager.default.attributesOfItem(atPath: dir.path)) != nil {
                do { try FileManager.default.removeItem(at: dir) } catch {
                    throw AviaryError(.internal, message: "The browser data could not be removed.")
                }
            }
            return list.map {
                GatewayBrowserCookie(
                    site: $0.site, host: $0.host, name: $0.name, placeholder: $0.placeholder,
                    value: nil, attrs: $0.attrs)
            }
        }
    }

    /// Every kept sign-in by scope and site, with no value.
    public func signIns() throws(AviaryError) -> [BrowserSignIn] {
        var byKey: [String: BrowserSignIn] = [:]
        let scopes =
            (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.filter(
                BrowserScopeID.isValid) ?? []
        for scope in scopes {
            let used =
                (try? FileManager.default.attributesOfItem(
                    atPath: root.appendingPathComponent(scope).path))?[.modificationDate] as? Date
            let sites: [String] = lock.withLock { _ in
                guard var list = try? load(scope) else { return [] }
                defer { Self.zero(&list) }
                return list.map(\.site)
            }
            for site in sites {
                byKey[
                    "\(scope) \(site)",
                    default: BrowserSignIn(
                        scope: scope, site: site, cookies: 0, passwords: 0, lastUsed: used)
                ].cookies += 1
            }
        }
        for item in try secrets.items() {
            byKey[
                "\(item.scope) \(item.site)",
                default: BrowserSignIn(
                    scope: item.scope, site: item.site, cookies: 0, passwords: 0, lastUsed: nil)
            ]
            .passwords += 1
        }
        return byKey.values.sorted { ($0.scope, $0.site) < ($1.scope, $1.site) }
    }

    /// How long the person lets shared sign-ins stay. Nil days: until removed. A run
    /// scope has no time: it goes with its run.
    public struct Keep: Sendable, Equatable, Codable {
        public var projectDays: Int?
        public var allDays: Int?
        public init(projectDays: Int? = nil, allDays: Int? = nil) {
            self.projectDays = projectDays
            self.allDays = allDays
        }
        /// The times Settings offers: until removed, 7 days, 30 days.
        public static let choices: [Int?] = [nil, 7, 30]
        public var isValid: Bool {
            Self.choices.contains(projectDays) && Self.choices.contains(allDays)
        }
    }

    private var keepFile: URL { root.appendingPathComponent("keep.json") }

    /// The kept times; "until removed" for both when the file is missing or unreadable.
    public func keep() -> Keep {
        guard let data = try? Data(contentsOf: keepFile),
            let keep = try? JSONDecoder().decode(Keep.self, from: data), keep.isValid
        else { return Keep() }
        return keep
    }

    /// Saves the kept times. Only 7 and 30 days or none are valid.
    public func setKeep(_ keep: Keep) throws(AviaryError) {
        guard keep.isValid else {
            throw AviaryError(
                .invalidState, message: "Sign-ins stay until removed, 7 days or 30 days.")
        }
        do {
            try prepare(root)
            try JSONEncoder().encode(keep).write(to: keepFile, options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "The sign-in time could not be saved.")
        }
    }

    private var startPageFile: URL { root.appendingPathComponent("start-page.json") }

    private struct StartPage: Codable { var page: String }

    /// The page a new run's browser opens first; "" is a blank tab. The default
    /// when the file is missing, unreadable or not a valid page.
    public func startPage() -> String {
        guard let data = try? Data(contentsOf: startPageFile),
            let saved = try? JSONDecoder().decode(StartPage.self, from: data),
            BrowserStartPage.isValid(saved.page)
        else { return BrowserStartPage.standard }
        return saved.page
    }

    /// Saves the start page. Only an http or https URL, or "" for a blank tab, is valid.
    public func setStartPage(_ page: String) throws(AviaryError) {
        guard BrowserStartPage.isValid(page) else {
            throw AviaryError(
                .invalidState, message: "The start page must be an http or https address.")
        }
        do {
            try prepare(root)
            try JSONEncoder().encode(StartPage(page: page)).write(
                to: startPageFile, options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "The start page could not be saved.")
        }
    }

    private var foldersFile: URL { root.appendingPathComponent("folders.json") }

    /// The project folder of each project scope, so Settings can name it. Only a name for the
    /// person; nothing depends on it.
    public func folder(scope: String) -> String? {
        guard let data = try? Data(contentsOf: foldersFile),
            let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return nil }
        return map[scope]
    }

    public func setFolder(_ path: String, scope: String) {
        lock.withLock { _ in
            var map =
                (try? Data(contentsOf: foldersFile)).flatMap {
                    try? JSONDecoder().decode([String: String].self, from: $0)
                } ?? [:]
            guard map[scope] != path else { return }
            map[scope] = path
            try? prepare(root)
            try? JSONEncoder().encode(map).write(to: foldersFile, options: .atomic)
        }
    }

    /// Marks a scope as used now, so a scope in use never expires.
    public func touch(scope: String) {
        guard let dir = try? folder(scope) else { return }
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: dir.path)
    }

    /// Removes the scopes unused for longer than the person chose (project and all scopes).
    /// A run that uses a pruned scope keeps nothing more (the generation rises).
    @discardableResult
    public func prune(now: Date? = nil) throws(AviaryError) -> [String] {
        let chosen = keep()
        let time = now ?? self.now()
        let scopes =
            (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.filter {
                BrowserScopeID.isValid($0) && !$0.hasPrefix("run-")
            } ?? []
        var removed: [String] = []
        for scope in scopes {
            guard let days = scope == "all" ? chosen.allDays : chosen.projectDays else { continue }
            let limit = time.addingTimeInterval(-Double(days) * 86_400)
            let used =
                (try? FileManager.default.attributesOfItem(
                    atPath: root.appendingPathComponent(scope).path))?[.modificationDate] as? Date
            if let used, used < limit {
                try remove(scope: scope)
                removed.append(scope)
            }
        }
        return removed
    }

    /// Removes one site of a scope: its cookies, its passwords and, when the scope keeps a
    /// profile, nothing of it (the profile holds the pages' own data and goes only with the
    /// whole scope). Returns the placeholders removed, so a running injector can drop them.
    public func remove(scope: String, site: String) throws(AviaryError) -> [GatewayBrowserCookie] {
        _ = try folder(scope)
        return try lock.withLock { gens throws(AviaryError) in
            gens[scope, default: 0] += 1
            var list = (try? load(scope)) ?? []
            defer { Self.zero(&list) }
            try secrets.delete(scope: scope, site: site)
            let gone = list.filter { $0.site == site }
            guard !gone.isEmpty else { return [] }
            var rest = list.filter { $0.site != site }
            defer { Self.zero(&rest) }
            if rest.isEmpty {
                try? FileManager.default.removeItem(at: try cookieFile(scope))
            } else {
                try store(rest, scope)
            }
            return gone.map {
                GatewayBrowserCookie(
                    site: $0.site, host: $0.host, name: $0.name, placeholder: $0.placeholder,
                    value: nil, attrs: $0.attrs)
            }
        }
    }
}

/// The cap on the cookie records one run's gateway may send. 50
/// records and 256 KiB of values in each second. Past it the records are dropped and the run's
/// trace says so once; a dropped cookie is lost, never leaked (the VM has its placeholder).
public final class BrowserCookieRate: Sendable {
    public static let maxPerSecond = 50
    public static let maxBytesPerSecond = 256 << 10
    public static let droppedReason =
        "Sites set sign-in cookies faster than Aviary keeps them; some were not kept."

    public enum Admit: Sendable, Equatable {
        case take
        /// The first record dropped in the run: trace it.
        case dropFirst
        case drop
    }

    private struct State {
        var window: ContinuousClock.Instant?
        var count = 0
        var bytes = 0
        var traced = false
    }

    private let state = Mutex(State())

    public init() {}

    public func admit(bytes: Int, at now: ContinuousClock.Instant) -> Admit {
        state.withLock { s in
            if s.window.map({ now - $0 >= .seconds(1) }) ?? true {
                s.window = now
                s.count = 0
                s.bytes = 0
            }
            if s.count < Self.maxPerSecond, s.bytes + bytes <= Self.maxBytesPerSecond {
                s.count += 1
                s.bytes += bytes
                return .take
            }
            if s.traced { return .drop }
            s.traced = true
            return .dropFirst
        }
    }
}

/// Reads a kept profile back as the plain tar, one sealed chunk at a time.
public final class BrowserProfileReader {
    private let handle: FileHandle
    private let key: SymmetricKey
    private let scope: String
    private var index: UInt64 = 0
    private var done = false

    init(handle: FileHandle, key: SymmetricKey, scope: String) throws(AviaryError) {
        self.handle = handle
        self.key = key
        self.scope = scope
        guard (try? handle.read(upToCount: 8)) == BrowserData.profileMagic else {
            try? handle.close()
            throw Self.broken()
        }
    }

    deinit { try? handle.close() }

    private static func broken() -> AviaryError {
        AviaryError(.invalidState, message: "The kept browser profile could not be opened.")
    }

    /// The next plain bytes of the tar, or nil at its end.
    public func next() throws(AviaryError) -> [UInt8]? {
        while !done {
            guard let head = try? handle.read(upToCount: 5), head.count == 5, head[0] <= 1 else {
                throw Self.broken()
            }
            let last = head[0] == 1
            let length = head.dropFirst().reduce(0) { $0 << 8 | Int($1) }
            guard length <= BrowserData.profileChunkBytes + 28,
                let sealed = try? handle.read(upToCount: length), sealed.count == length
            else { throw Self.broken() }
            let aad = BrowserData.profileAAD(scope, index: index, last: last)
            guard let box = try? AES.GCM.SealedBox(combined: sealed),
                var plain = try? AES.GCM.open(box, using: key, authenticating: aad)
            else { throw Self.broken() }
            defer { plain.resetBytes(in: 0..<plain.count) }
            index += 1
            if last {
                // Nothing may follow the last chunk.
                guard plain.isEmpty, (try? handle.read(upToCount: 1))?.isEmpty ?? true else {
                    throw Self.broken()
                }
                done = true
                return nil
            }
            guard !plain.isEmpty else { throw Self.broken() }
            return [UInt8](plain)
        }
        return nil
    }
}

/// The host's check of a profile tar before it is kept: only folders and files
/// (and PAX headers that name them), every name relative with no `..` and inside the allow
/// list, within the guest's limits. PAX records are read by their length, and every key but
/// the path and the times is refused, so Go's reader sees what was checked.
public enum ProfileTar {
    /// The profile parts kept, as the guest's `kept`.
    static let keptParts = [
        "Default/Local Storage", "Default/IndexedDB", "Default/Session Storage",
    ]

    /// Whether a clean entry name is an allow-listed part, inside one, or a folder that leads
    /// to one.
    static func isKept(_ raw: String, folder: Bool) -> Bool {
        var name = raw
        if name.hasSuffix("/") { name.removeLast() }
        if folder, name == "Default" { return true }
        if name == "Default/Cookies" { return !folder }
        return keptParts.contains { name == $0 || name.hasPrefix($0 + "/") }
    }

    public static func check(_ url: URL) throws(AviaryError) {
        let refused = AviaryError(.invalidState, message: "The browser profile was refused.")
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw refused }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int64.init) ?? -1
        guard size >= 0, size <= BrowserData.maxProfileBytes, size % 512 == 0 else { throw refused }
        var offset: Int64 = 0
        var entries = 0
        var paxPath: String?
        var paxPending = false
        while true {
            guard offset + 512 <= size else { throw refused }
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                let block = try? handle.read(upToCount: 512), block.count == 512
            else { throw refused }
            let b = [UInt8](block)
            if b.allSatisfy({ $0 == 0 }) {
                guard !paxPending else { throw refused }
                return
            }
            entries += 1
            guard entries <= BrowserData.maxProfileEntries, checksumOK(b) else { throw refused }
            guard let entrySize = octal(b[124..<136]), entrySize >= 0 else { throw refused }
            let type = b[156]
            var name = text(b[0..<100])
            if b[257..<262].elementsEqual(Array("ustar".utf8)) {
                let prefix = text(b[345..<500])
                if !prefix.isEmpty { name = prefix + "/" + name }
            }
            let dataStart = offset + 512
            let padded = (entrySize + 511) / 512 * 512
            guard dataStart + padded <= size else { throw refused }
            switch type {
            case UInt8(ascii: "x"):
                guard !paxPending, entrySize <= 64 * 1024,
                    (try? handle.seek(toOffset: UInt64(dataStart))) != nil,
                    let data = try? handle.read(upToCount: Int(entrySize)),
                    data.count == Int(entrySize),
                    let records = paxRecords([UInt8](data))
                else { throw refused }
                paxPath = records["path"]
                paxPending = true
            case 0, UInt8(ascii: "0"), UInt8(ascii: "5"):
                if let p = paxPath { name = p }
                paxPath = nil
                paxPending = false
                let folder = type == UInt8(ascii: "5")
                guard isClean(name), isKept(name, folder: folder), !folder || entrySize == 0
                else { throw refused }
            default:
                throw refused
            }
            offset = dataStart + padded
        }
    }

    static func isClean(_ raw: String) -> Bool {
        var name = raw
        if name.hasSuffix("/") { name.removeLast() }
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0")
        else { return false }
        return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    private static func text(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func octal(_ bytes: ArraySlice<UInt8>) -> Int64? {
        let digits = bytes.filter { $0 != 0 && $0 != 0x20 }
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x37 }) else {
            return digits.isEmpty ? 0 : nil
        }
        return Int64(String(decoding: digits, as: UTF8.self), radix: 8)
    }

    private static func checksumOK(_ b: [UInt8]) -> Bool {
        guard let want = octal(b[148..<156]) else { return false }
        var sum: Int64 = 0
        for (i, c) in b.enumerated() { sum += (148..<156).contains(i) ? 0x20 : Int64(c) }
        return sum == want
    }

    /// The PAX keys a profile entry may carry: its path and its times. `size`, `linkpath` and
    /// every other key are refused.
    static let paxKeys: Set<String> = ["path", "mtime", "atime", "ctime"]

    /// Parses PAX records (`<length> <key>=<value>\n`) by their length; nil for a record that
    /// is malformed or has a refused key.
    static func paxRecords(_ data: [UInt8]) -> [String: String]? {
        var out: [String: String] = [:]
        var at = 0
        while at < data.count {
            guard let space = data[at...].firstIndex(of: 0x20), space - at <= 8,
                space > at, data[at..<space].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                let length = Int(String(decoding: data[at..<space], as: UTF8.self)),
                length > space - at + 1, at + length <= data.count, data[at + length - 1] == 0x0A
            else { return nil }
            let record = data[(space + 1)..<(at + length - 1)]
            guard let eq = record.firstIndex(of: 0x3D) else { return nil }
            let key = String(decoding: record[record.startIndex..<eq], as: UTF8.self)
            let value = String(decoding: record[(eq + 1)...], as: UTF8.self)
            guard paxKeys.contains(key), out[key] == nil else { return nil }
            out[key] = value
            at += length
        }
        return out
    }
}
