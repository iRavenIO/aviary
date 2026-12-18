import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// The check of the folders of a Direct mount run of several roots (desktop SSH plan, D5a).
/// Everything lives under one temporary folder; nothing touches the real home.
private struct World {
    let base: String
    let home: String
    let forbidden: ForbiddenFolders

    init() throws {
        let raw = NSTemporaryDirectory() + "aviary-roots-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        base = ShareRoot.realPath(raw)!
        home = base + "/home"
        for folder in [home, home + "/.aviary", base + "/data", base + "/sys"] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
        forbidden = ForbiddenFolders(
            homeFolder: home, configRoot: home + "/.aviary", dataFolder: base + "/data",
            systemFolders: [base + "/sys"])
    }

    func make(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }

    /// The refusal message, or nil when every root opened.
    func refusal(_ paths: [String], uid: uid_t = getuid(), below: String? = nil) -> String? {
        do {
            let roots = try DirectRoots.open(
                paths: paths, forbidden: forbidden, base: below ?? home, uid: uid)
            for root in roots { root.close() }
            return nil
        } catch {
            #expect(error.code == .shareRefused)
            return error.message
        }
    }
}

@Suite struct DirectRootsTests {
    @Test func severalGoodRootsOpenInOrder() throws {
        let w = try World()
        defer { w.remove() }
        let a = w.home + "/code"
        let b = w.home + "/notes/deep"
        try w.make(a)
        try w.make(b)
        let roots = try DirectRoots.open(paths: [a, b], forbidden: w.forbidden, base: w.home)
        defer { for root in roots { root.close() } }
        #expect(roots.map(\.url.path) == [a, b])
    }

    @Test func noRootsAndTooManyRootsAreRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(w.refusal([]) != nil)
        var paths: [String] = []
        for index in 0...DirectRoots.maxRoots {
            let path = w.home + "/r\(index)"
            try w.make(path)
            paths.append(path)
        }
        #expect(w.refusal(paths) != nil)
        // The limit itself opens.
        #expect(w.refusal(Array(paths.dropLast())) == nil)
    }

    /// Negative: each rule refuses the whole request and names the first bad root.
    @Test func eachRuleRefusesAndNamesTheRoot() throws {
        let w = try World()
        defer { w.remove() }
        let good = w.home + "/good"
        try w.make(good)
        let real = w.home + "/real"
        try w.make(real)
        try FileManager.default.createSymbolicLink(
            atPath: w.home + "/link", withDestinationPath: real)
        let file = w.home + "/file"
        FileManager.default.createFile(atPath: file, contents: Data())
        try w.make(w.home + "/Library/Mail")
        try w.make(w.home + "/.ssh")
        try w.make(w.home + "/code/inner")
        let cases: [(String, String)] = [
            ("relative/path", "relative"), (w.home + "/good/../good", "dotdot"),
            (w.home + "/./good", "dot"), (w.home + "//good", "empty part"),
            (good + "/", "trailing slash"), (w.home + "/missing", "missing"),
            (w.home + "/link", "a link"), (w.home + "/link/", "a link, slash"),
            (file, "a file"), (w.base + "/data", "outside the base"),
            (w.home, "the base itself"), (w.home + "/Library/Mail", "~/Library"),
            (w.home + "/.ssh", "a dot-folder"), (w.home + "/.aviary", "the config folder"),
        ]
        for (bad, why) in cases {
            let message = w.refusal([good, bad])
            #expect(message != nil, "\(why)")
            #expect(message?.contains(bad) == true || bad.hasSuffix("/") || bad == w.home, "\(why)")
            #expect(message?.contains(good + " ") != true, "the good root is not blamed: \(why)")
        }
        // The first bad root is the one named, whatever follows.
        let message = w.refusal([good, w.home + "/missing", w.home + "/link"])
        #expect(message?.contains(w.home + "/missing") == true)
    }

    @Test func aRootBehindALinkedParentIsRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.home + "/real/project")
        try FileManager.default.createSymbolicLink(
            atPath: w.home + "/via", withDestinationPath: w.home + "/real")
        #expect(w.refusal([w.home + "/via/project"]) != nil)
    }

    @Test func aRootOwnedBySomeoneElseIsRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.home + "/mine")
        #expect(w.refusal([w.home + "/mine"]) == nil)
        #expect(w.refusal([w.home + "/mine"], uid: getuid() &+ 1)?.contains("not owned") == true)
    }

    @Test func oneRootInsideAnotherIsRefusedInEitherOrder() throws {
        let w = try World()
        defer { w.remove() }
        let outer = w.home + "/code"
        let inner = w.home + "/code/sub"
        try w.make(inner)
        #expect(w.refusal([outer, inner])?.contains("overlaps") == true)
        #expect(w.refusal([inner, outer])?.contains("overlaps") == true)
        #expect(w.refusal([outer, outer])?.contains("overlaps") == true)
        // A folder that only shares a name prefix is not inside.
        try w.make(w.home + "/codex")
        #expect(w.refusal([outer, w.home + "/codex"]) == nil)
    }

    @Test func theDefaultBaseIsUsers() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.home + "/code")
        let message = w.refusal([w.home + "/code"], below: "/Users/")
        #expect(message?.contains("is not below /Users/") == true)
    }
}
