import AviaryCredentials
import AviaryGateway
import AviaryKit
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Browser data scopes. Temporary folders and memory
/// stores only: never the real data root or the login Keychain.
@Suite struct BrowserDataTests {
    static let real = "SessReal-0123456789"
    static let placeholder = "avs_" + String(repeating: "Ab1", count: 10) + "Xy"
    static let run = RunID(ulid: ULID(value: 7))

    final class Clock: Sendable {
        let time = Mutex(Date())
        func advance(_ seconds: Double) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    final class Fixture {
        let root: URL
        let keys = MemoryBrowserDataKeyStore()
        let secrets = MemoryBrowserSecretStore()
        let clock = Clock()
        let data: BrowserData

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-browser-data-\(UUID().uuidString)/browser", isDirectory: true)
            let clock = clock
            data = BrowserData(
                root: root, keys: keys, secrets: secrets, now: { clock.time.withLock { $0 } })
            try FileManager.default.createDirectory(
                at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    }

    static func seen(
        _ scope: String, value: String? = real, name: String = "sid",
        placeholder: String = placeholder, attrs: String = "Path=/"
    ) throws -> GatewayBrowserCookieSeen {
        GatewayBrowserCookieSeen(
            scope: scope,
            cookie: GatewayBrowserCookie(
                site: "example.com", host: "www.example.com", name: name,
                placeholder: placeholder, value: try value.map { try Secret(text: $0) },
                attrs: attrs))
    }

    /// The plain tar of a scope's kept profile, read back through the restore's reader.
    static func restored(_ data: BrowserData, _ scope: String) throws -> [UInt8]? {
        guard let reader = try data.openProfile(scope) else { return nil }
        var out: [UInt8] = []
        while let chunk = try reader.next() { out += chunk }
        return out
    }

    @Test func scopeIDs() {
        let a = BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 7)
        #expect(a.hasPrefix("project-") && a.count == 24)
        #expect(BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 7) == a)
        #expect(BrowserScopes.id(.all, run: Self.run, projectScope: a) == "all")
        #expect(BrowserScopes.id(.project, run: Self.run, projectScope: a) == a)
        #expect(
            BrowserScopes.id(.run, run: Self.run, projectScope: a)
                == BrowserSecretHosts.runScope(Self.run))
    }

    /// The device number changes with a restart of the Mac; the project's sign-ins must not go.
    @Test func aRestartOfTheMacKeepsTheScope() {
        func scope(_ uuid: String?, device: UInt64) -> String {
            BrowserScopes.project(
                id: "one-abc123", volumeUUID: uuid, volumeID: device, fileID: 7)
        }
        #expect(scope("A", device: 1) == scope("A", device: 2))
        #expect(scope("A", device: 1) != scope("B", device: 1))
        #expect(scope(nil, device: 1) != scope(nil, device: 2))
    }

    /// Negative: the scope follows the project, not its path. A folder
    /// deleted and made again at the same path keeps the project id (made from the path) but
    /// has a new inode, so it gets a new, empty scope; another project at that path too.
    @Test func aNewProjectAtTheSamePathGetsNothing() {
        let old = BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 7)
        #expect(BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 8) != old)
        #expect(BrowserScopes.project(id: "one-abc124", volumeID: 1, fileID: 7) != old)
        #expect(BrowserScopes.project(id: "one-abc123", volumeID: 2, fileID: 7) != old)
        let now = BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 8)
        #expect(!BrowserScopes.mayUse(old, run: Self.run, projectScope: now))
    }

    /// Negative: a run of another project never gets this project's scope, nor another run's.
    @Test func anotherProjectNeverGetsTheScope() {
        let mine = BrowserScopes.project(id: "one-abc123", volumeID: 1, fileID: 7)
        let two = BrowserScopes.project(id: "two-abc123", volumeID: 1, fileID: 9)
        #expect(BrowserScopes.mayUse(mine, run: Self.run, projectScope: mine))
        #expect(!BrowserScopes.mayUse(mine, run: Self.run, projectScope: two))
        #expect(!BrowserScopes.mayUse("run-other", run: Self.run, projectScope: mine))
        #expect(BrowserScopes.mayUse("all", run: Self.run, projectScope: two))
    }

    @Test func keptCookiesComeBackAsStartFrames() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        try f.data.keep(
            Self.seen("all", value: "SessReal-second-value"), runScope: "all", generation: 0)
        let frames = try f.data.startFrames(scope: "all")
        #expect(frames.count == 1 && frames[0].run && frames[0].items.count == 1)
        #expect(
            frames[0].items[0].value?.withBytes { Array($0) } == Array("SessReal-second-value".utf8)
        )
        // An empty scope still switches the swap on.
        let empty = try f.data.startFrames(scope: "run-x1")
        #expect(empty.count == 1 && empty[0].run && empty[0].items.isEmpty)
    }

    /// Negative: a record for another scope than the run's is refused.
    @Test func aCookieOfAnotherScopeIsRefused() throws {
        let f = try Fixture()
        #expect(throws: AviaryError.self) {
            try f.data.keep(
                Self.seen(BrowserScopes.project(id: "b", volumeID: 1, fileID: 1)), runScope: "all",
                generation: 0)
        }
        #expect(try f.data.cookies(BrowserScopes.project(id: "b", volumeID: 1, fileID: 1)).isEmpty)
    }

    /// Negative: the cookie file holds no value in clear, and cannot be read without the
    /// Keychain key or with another key.
    @Test func theCookieFileIsUnreadableWithoutTheKey() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        let file = f.root.appendingPathComponent("all/cookies.json.enc")
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("SessReal"))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let noKey = BrowserData(root: f.root, keys: MemoryBrowserDataKeyStore(), secrets: f.secrets)
        #expect(throws: AviaryError.self) { _ = try noKey.cookies("all") }
        let otherKey = BrowserData(
            root: f.root, keys: MemoryBrowserDataKeyStore(key: SymmetricKey(size: .bits256)),
            secrets: f.secrets)
        #expect(throws: AviaryError.self) { _ = try otherKey.cookies("all") }
        do {
            _ = try otherKey.cookies("all")
        } catch {
            #expect(!error.message.contains("SessReal"))
        }
        // A changed byte is refused too.
        var changed = bytes
        changed[changed.count - 1] ^= 0x01
        try changed.write(to: file)
        #expect(throws: AviaryError.self) { _ = try f.data.cookies("all") }
    }

    /// Negative: clearing a scope removes its cookies, its profile and its Keychain passwords,
    /// returns the placeholders for the injector, and leaves other scopes alone.
    @Test func clearingAScopeRemovesEverything() throws {
        let f = try Fixture()
        let project = BrowserScopes.project(id: "Users-p-one", volumeID: 1, fileID: 1)
        try f.data.keep(Self.seen(project), runScope: project, generation: 0)
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        try f.secrets.save(
            scope: project, site: "www.example.com", user: "", secret: Secret(text: "Password-1"))
        try f.secrets.save(
            scope: "all", site: "www.example.com", user: "", secret: Secret(text: "Password-2"))
        let tar = f.root.deletingLastPathComponent().appendingPathComponent("p.tar")
        try Data(Self.tar([("Default/", "5", 0)])).write(to: tar)
        try f.data.keepProfile(tar, scope: project, generation: 0)
        #expect(try f.data.hasProfile(project))
        let signIns = try f.data.signIns()
        #expect(
            signIns.contains { $0.scope == project && $0.site == "example.com" && $0.cookies == 1 })
        #expect(
            signIns.contains {
                $0.scope == project && $0.site == "www.example.com" && $0.passwords == 1
            })

        let gone = try f.data.remove(scope: project)
        #expect(gone.count == 1 && gone[0].value == nil && gone[0].placeholder == Self.placeholder)
        #expect(try f.data.cookies(project).isEmpty)
        #expect(try !f.data.hasProfile(project))
        #expect(
            !FileManager.default.fileExists(atPath: f.root.appendingPathComponent(project).path))
        #expect(try f.secrets.items().allSatisfy { $0.scope != project })
        #expect(try f.data.cookies("all").count == 1)
        #expect(try f.secrets.items().contains { $0.scope == "all" })
    }

    /// Negative: a profile tar with `..`, an absolute path, a link, a bad checksum, a cut end,
    /// or over the size limit is refused, and the kept profile stays.
    @Test func aCorruptOrEscapingProfileIsRefused() throws {
        let f = try Fixture()
        let dir = f.root.deletingLastPathComponent()
        let good = dir.appendingPathComponent("good.tar")
        try Data(Self.tar([("Default/", "5", 0), ("Default/Cookies", "0", 3)])).write(to: good)
        try f.data.keepProfile(good, scope: "all", generation: 0)
        let kept = try #require(try Self.restored(f.data, "all"))

        var corrupt = Self.tar([("Default/x", "0", 1)])
        corrupt[148] = UInt8(ascii: "7")
        var cut = Self.tar([("Default/x", "0", 1)])
        cut.removeLast(1024)
        let bad: [String: [UInt8]] = [
            "dot dot": Self.tar([("../escape", "0", 1)]),
            "nested": Self.tar([("Default/../../escape", "0", 1)]),
            "absolute": Self.tar([("/etc/passwd", "0", 1)]),
            "symlink": Self.tar([("Default", "2", 0)]),
            "hard link": Self.tar([("x", "1", 0)]),
            "checksum": corrupt,
            "cut": cut,
            "empty": [],
            "pax escape": Self.tar(
                [("PaxHeader", "x", -1), ("Default/Cookies", "0", 1)], pax: "../../out"),
            // Records are read by their length; a size or linkpath override, an
            // unknown key, or a record whose length does not fit is refused.
            "pax newline": Self.tar(
                [("PaxHeader", "x", -1), ("Default/Cookies", "0", 1)],
                paxBody: "31 path=Default/Cookies\nsize=9\n"),
            "pax size": Self.tar(
                [("PaxHeader", "x", -1), ("Default/Cookies", "0", 1)], paxBody: "12 size=900\n"),
            "pax linkpath": Self.tar(
                [("PaxHeader", "x", -1), ("Default/Cookies", "0", 1)],
                paxBody: "17 linkpath=/etc\n"),
            "pax bad length": Self.tar(
                [("PaxHeader", "x", -1), ("Default/Cookies", "0", 1)],
                paxBody: "99 path=Default/Cookies\n"),
            "pax at end": Self.tar([("PaxHeader", "x", -1)], pax: "Default/Cookies"),
            // Only the allow-listed parts are kept.
            "preferences": Self.tar([("Default/Preferences", "0", 1)]),
            "extension": Self.tar([("Default/Extensions/a/manifest.json", "0", 1)]),
            "local state": Self.tar([("Local State", "0", 1)]),
            "cookies folder": Self.tar([("Default/Cookies", "5", 0)]),
        ]
        for (name, bytes) in bad {
            let url = dir.appendingPathComponent("\(name).tar")
            try Data(bytes).write(to: url)
            #expect(throws: AviaryError.self, "\(name)") {
                try f.data.keepProfile(url, scope: "all", generation: 0)
            }
        }
        // Oversize: a sparse file past the limit.
        let big = dir.appendingPathComponent("big.tar")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(BrowserData.maxProfileBytes) + 512)
        try h.close()
        #expect(throws: AviaryError.self) {
            try f.data.keepProfile(big, scope: "all", generation: 0)
        }
        #expect(try Self.restored(f.data, "all") == kept)
    }

    /// Shared scopes unused for longer than the chosen days go; run scopes stay with the run.
    @Test func pruneRemovesOldSharedScopes() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        try f.data.keep(Self.seen("run-x1"), runScope: "run-x1", generation: 0)
        let later = Date().addingTimeInterval(40 * 86_400)
        // Until removed (the default): nothing goes.
        #expect(try f.data.prune(now: later).isEmpty)
        try f.data.setKeep(.init(projectDays: nil, allDays: 30))
        #expect(try f.data.prune(now: later) == ["all"])
        #expect(try f.data.cookies("all").isEmpty)
        #expect(try f.data.cookies("run-x1").count == 1)
    }

    /// The start page is iraven.io until set; "" is a blank tab; a page that is not
    /// http or https is refused (negative) and leaves the saved one.
    @Test func theStartPageIsChecked() throws {
        let f = try Fixture()
        #expect(f.data.startPage() == "https://iraven.io")
        try f.data.setStartPage("http://127.0.0.1:8080/")
        #expect(f.data.startPage() == "http://127.0.0.1:8080/")
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "--flag", "https://a b/"] {
            #expect(throws: AviaryError.self) { try f.data.setStartPage(bad) }
        }
        #expect(f.data.startPage() == "http://127.0.0.1:8080/")
        try f.data.setStartPage("")
        #expect(f.data.startPage() == "")
    }

    /// The times are 7 days, 30 days or until removed; another number is refused. A scope in
    /// use is marked used and so does not expire; the project time does not touch `all`.
    @Test func theKeptTimesAreChecked() throws {
        let f = try Fixture()
        #expect(f.data.keep() == .init())
        #expect(throws: AviaryError.self) { try f.data.setKeep(.init(projectDays: 5)) }
        try f.data.setKeep(.init(projectDays: 7, allDays: nil))
        #expect(f.data.keep() == .init(projectDays: 7, allDays: nil))
        let project = BrowserScopes.project(id: "Users-p-one", volumeID: 1, fileID: 1)
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        try f.data.keep(Self.seen(project), runScope: project, generation: 0)
        let later = Date().addingTimeInterval(8 * 86_400)
        f.data.touch(scope: project)
        #expect(try f.data.prune(now: later) == [project])
        #expect(try f.data.cookies("all").count == 1)
    }

    /// Removing one site clears its cookies and passwords and leaves the scope's other sites.
    @Test func removingOneSiteLeavesTheOthers() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        var other = try Self.seen(
            "all", name: "o", placeholder: "avs_" + String(repeating: "Cd2", count: 10) + "Zz")
        other.cookie.site = "other.org"
        try f.data.keep(other, runScope: "all", generation: 0)
        try f.secrets.save(
            scope: "all", site: "example.com", user: "", secret: Secret(text: "Password-1"))
        try f.secrets.save(
            scope: "all", site: "other.org", user: "", secret: Secret(text: "Password-2"))
        let gone = try f.data.remove(scope: "all", site: "example.com")
        #expect(gone.count == 1 && gone[0].value == nil)
        #expect(try f.data.cookies("all").map(\.site) == ["other.org"])
        #expect(try f.secrets.items().map(\.site) == ["other.org"])
        #expect(f.data.generation("all") == 1)
    }

    /// The whole browser folder is out of backups, and the leftovers of a stopped save go at
    /// the next start.
    @Test func theRootIsOutOfBackupsAndLeftoversGo() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        let excluded = try f.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(excluded.isExcludedFromBackup == true)
        let stray = f.root.appendingPathComponent(".profile-1.enc")
        let strayCookies = f.root.appendingPathComponent("all/.cookies.2")
        FileManager.default.createFile(atPath: stray.path, contents: Data([1]))
        FileManager.default.createFile(atPath: strayCookies.path, contents: Data([1]))
        f.data.removeLeftovers()
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        #expect(!FileManager.default.fileExists(atPath: strayCookies.path))
        #expect(try f.data.cookies("all").count == 1)
    }

    /// Negative: the kept profile is encrypted at rest, opens only with the key and
    /// in its own scope, a cut file is refused, and the scope folder is out of backups.
    @Test func theProfileIsEncryptedAtRest() throws {
        let f = try Fixture()
        let dir = f.root.deletingLastPathComponent()
        let tar = dir.appendingPathComponent("p.tar")
        let marker = "PLAINPROFILEMARKER"
        var bytes = Self.tar([("Default/", "5", 0), ("Default/Cookies", "0", 600_000)])
        let at = 1024 + 100
        for (i, b) in marker.utf8.enumerated() { bytes[at + i] = b }
        bytes += [UInt8](repeating: 0, count: 0)
        try Data(bytes).write(to: tar)
        try f.data.keepProfile(tar, scope: "all", generation: f.data.generation("all"))
        let file = f.root.appendingPathComponent("all/profile.tar.enc")
        let sealed = try Data(contentsOf: file)
        #expect(sealed.range(of: Data(marker.utf8)) == nil)
        #expect(try Self.restored(f.data, "all") == bytes)
        let values = try f.root.appendingPathComponent("all").resourceValues(forKeys: [
            .isExcludedFromBackupKey
        ])
        #expect(values.isExcludedFromBackup == true)

        let otherKey = BrowserData(
            root: f.root, keys: MemoryBrowserDataKeyStore(key: SymmetricKey(size: .bits256)),
            secrets: f.secrets)
        #expect(throws: AviaryError.self) { _ = try Self.restored(otherKey, "all") }
        // Moved into another scope's folder, it does not open there.
        let project = BrowserScopes.project(id: "Users-p-one", volumeID: 1, fileID: 1)
        try FileManager.default.createDirectory(
            at: f.root.appendingPathComponent(project), withIntermediateDirectories: true)
        try sealed.write(to: f.root.appendingPathComponent("\(project)/profile.tar.enc"))
        #expect(throws: AviaryError.self) { _ = try Self.restored(f.data, project) }
        // Cut after the first chunk: refused, not read as a shorter tar.
        try sealed.prefix(sealed.count - 40).write(to: file)
        #expect(throws: AviaryError.self) { _ = try Self.restored(f.data, "all") }
    }

    /// Negative: a cookie file moved into another scope's folder does not open.
    @Test func aCookieFileOpensOnlyInItsScope() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        let project = BrowserScopes.project(id: "Users-p-one", volumeID: 1, fileID: 1)
        try FileManager.default.createDirectory(
            at: f.root.appendingPathComponent(project), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: f.root.appendingPathComponent("all/cookies.json.enc"),
            to: f.root.appendingPathComponent("\(project)/cookies.json.enc"))
        #expect(throws: AviaryError.self) { _ = try f.data.cookies(project) }
    }

    /// Negative: a scope cleared while a run uses it stays empty: the run's later
    /// cookies and its profile save are dropped.
    @Test func aClearDuringARunWins() throws {
        let f = try Fixture()
        let project = BrowserScopes.project(id: "Users-p-one", volumeID: 1, fileID: 1)
        let atStart = f.data.generation(project)
        try f.data.keep(Self.seen(project), runScope: project, generation: atStart)
        try f.data.remove(scope: project)
        #expect(throws: AviaryError.self) {
            try f.data.keep(
                Self.seen(
                    project, placeholder: "avs_" + String(repeating: "Zz9", count: 10) + "Qq"),
                runScope: project, generation: atStart)
        }
        let tar = f.root.deletingLastPathComponent().appendingPathComponent("p.tar")
        try Data(Self.tar([("Default/", "5", 0)])).write(to: tar)
        #expect(throws: AviaryError.self) {
            try f.data.keepProfile(tar, scope: project, generation: atStart)
        }
        #expect(
            !FileManager.default.fileExists(atPath: f.root.appendingPathComponent(project).path))
        #expect(try f.data.cookies(project).isEmpty)
        // A run that starts after the clear keeps again.
        try f.data.keep(
            Self.seen(project), runScope: project, generation: f.data.generation(project))
        #expect(try f.data.cookies(project).count == 1)
    }

    /// Negative: a removal record, a cookie set with `Max-Age=0` or a past
    /// `Expires`, and a kept cookie that expires are all gone from the store.
    @Test func deletedAndExpiredCookiesLeaveTheStore() throws {
        let f = try Fixture()
        let other = "avs_" + String(repeating: "Zz9", count: 10) + "Qq"
        for removal in [
            try Self.seen("all", value: nil), try Self.seen("all", attrs: "Path=/; Max-Age=0"),
            try Self.seen("all", attrs: "Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT"),
        ] {
            try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
            #expect(try f.data.cookies("all").count == 1)
            try f.data.keep(removal, runScope: "all", generation: 0)
            #expect(try f.data.cookies("all").isEmpty)
            let file = try Data(contentsOf: f.root.appendingPathComponent("all/cookies.json.enc"))
            #expect(file.count < 200)
        }
        try f.data.keep(
            Self.seen("all", placeholder: other, attrs: "Path=/; Max-Age=60"), runScope: "all",
            generation: 0)
        #expect(try f.data.startFrames(scope: "all")[0].items.count == 1)
        f.clock.advance(61)
        #expect(try f.data.startFrames(scope: "all")[0].items.isEmpty)
    }

    /// Two cookies of the same name with different paths (two placeholders from
    /// av-injector) are both kept.
    @Test func sameNameOtherPathKeepsBoth() throws {
        let f = try Fixture()
        try f.data.keep(Self.seen("all"), runScope: "all", generation: 0)
        try f.data.keep(
            Self.seen(
                "all", placeholder: "avs_" + String(repeating: "Zz9", count: 10) + "Qq",
                attrs: "Path=/app"), runScope: "all", generation: 0)
        #expect(try f.data.cookies("all").count == 2)
    }

    /// Negative: past the cap of records or bytes in a second, records are
    /// dropped, and only the first drop is traced.
    @Test func theCookieRecordRateIsCapped() {
        let rate = BrowserCookieRate()
        let t0 = ContinuousClock.now
        for _ in 0..<BrowserCookieRate.maxPerSecond {
            #expect(rate.admit(bytes: 10, at: t0) == .take)
        }
        #expect(rate.admit(bytes: 10, at: t0) == .dropFirst)
        #expect(rate.admit(bytes: 10, at: t0) == .drop)
        let t1 = t0.advanced(by: .seconds(1))
        #expect(rate.admit(bytes: BrowserCookieRate.maxBytesPerSecond, at: t1) == .take)
        #expect(rate.admit(bytes: 1, at: t1) == .drop)
    }

    /// A small ustar writer for the tests: (name, type, size); size -1 is a PAX header.
    static func tar(
        _ entries: [(String, Character, Int)], pax: String = "", paxBody: String? = nil
    ) -> [UInt8] {
        var out: [UInt8] = []
        for (name, type, size) in entries {
            var body: [UInt8] = []
            if size < 0, let paxBody {
                body = Array(paxBody.utf8)
            } else if size < 0 {
                let rec = " path=\(pax)\n"
                let line = "\(rec.utf8.count + 2)\(rec)"
                body = Array(line.utf8)
            } else {
                body = [UInt8](repeating: 0x61, count: size)
            }
            var h = [UInt8](repeating: 0, count: 512)
            for (i, b) in name.utf8.prefix(100).enumerated() { h[i] = b }
            func put(_ s: String, _ at: Int) { for (i, b) in s.utf8.enumerated() { h[at + i] = b } }
            put("0000600\0", 100)
            put("0000000\0", 108)
            put("0000000\0", 116)
            put(String(format: "%011o\0", body.count), 124)
            put("00000000000\0", 136)
            h[156] = type.asciiValue!
            put("ustar\0", 257)
            put("00", 263)
            for i in 148..<156 { h[i] = 0x20 }
            let sum = h.reduce(0) { $0 + Int($1) }
            put(String(format: "%06o\0 ", sum), 148)
            out += h + body
            out += [UInt8](repeating: 0, count: (512 - body.count % 512) % 512)
        }
        return out + [UInt8](repeating: 0, count: 1024)
    }
}
