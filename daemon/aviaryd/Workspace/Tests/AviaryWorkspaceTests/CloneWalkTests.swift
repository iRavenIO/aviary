import AviaryKit
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// A temporary folder under `/tmp`-style temporary space, removed when the object goes away.
/// Nothing here touches the real home or the real data folder.
final class TempTree {
    let path: String

    init(_ label: String = "ws", short: Bool = false) throws {
        // A short path under /tmp, for a unix socket whose path must fit in 104 bytes.
        let raw =
            short
            ? "/tmp/aviary-ws-\(UUID().uuidString.prefix(8))"
            : NSTemporaryDirectory() + "aviary-ws-\(label)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        path = ShareRoot.realPath(raw)!
    }

    deinit {
        // Make every folder writable again so the removal can't be blocked by a test's modes.
        if let walker = FileManager.default.enumerator(atPath: path) {
            for case let sub as String in walker {
                chmod(path + "/" + sub, 0o700)
            }
        }
        try? FileManager.default.removeItem(atPath: path)
    }

    func full(_ relative: String) -> String {
        relative.hasPrefix("/") ? relative : path + "/" + relative
    }

    func folder(_ relative: String) throws {
        try FileManager.default.createDirectory(
            atPath: full(relative), withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ text: String, mode: mode_t = 0o644) throws {
        try folder((full(relative) as NSString).deletingLastPathComponent)
        try Data(text.utf8).write(to: URL(fileURLWithPath: full(relative)))
        chmod(full(relative), mode)
    }

    func link(_ relative: String, to target: String) throws {
        try folder((full(relative) as NSString).deletingLastPathComponent)
        try FileManager.default.createSymbolicLink(
            atPath: full(relative), withDestinationPath: target)
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOfFile: full(relative), encoding: .utf8)
    }

    /// True when something, even a dangling link, is at the path.
    func exists(_ relative: String) -> Bool {
        var st = stat()
        return lstat(full(relative), &st) == 0
    }

    func isLink(_ relative: String) -> Bool {
        var st = stat()
        return lstat(full(relative), &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
    }

    func isFolder(_ relative: String) -> Bool {
        var st = stat()
        return lstat(full(relative), &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    func linkTarget(_ relative: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: full(relative))
    }

    func names(_ relative: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: full(relative))) ?? []).sorted()
    }

    /// A digest of every path, type, mode, link target and file content below `relative`.
    func digest(_ relative: String = "") -> String {
        var hasher = SHA256()
        let base = full(relative)
        let subs = ((try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []).sorted()
        for sub in subs {
            var st = stat()
            guard lstat(base + "/" + sub, &st) == 0 else { continue }
            hasher.update(data: Data("\(sub)|\(st.st_mode)|".utf8))
            if st.st_mode & S_IFMT == S_IFREG {
                hasher.update(
                    data: (try? Data(contentsOf: URL(fileURLWithPath: base + "/" + sub))) ?? Data())
            } else if st.st_mode & S_IFMT == S_IFLNK {
                hasher.update(
                    data: Data(
                        (linkTarget(relative.isEmpty ? sub : relative + "/" + sub) ?? "").utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Opens a folder of the tree as a descriptor. The caller closes it.
    func descriptor(_ relative: String = "") -> Int32 {
        open(full(relative), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    }
}

@Suite struct CloneWalkTests {
    private func walk(
        _ source: TempTree, _ destination: TempTree, _ options: CloneWalk = CloneWalk()
    ) throws -> CloneWalk.Report {
        let from = source.descriptor()
        let to = destination.descriptor()
        defer {
            close(from)
            close(to)
        }
        return try options.run(from: from, to: to)
    }

    private func project() throws -> TempTree {
        let tree = try TempTree("src")
        try tree.write("README.md", "hello\n")
        try tree.write("src/main.swift", "print(1)\n", mode: 0o755)
        try tree.write("src/deep/a/b/c.txt", "deep\n")
        try tree.folder("empty")
        return tree
    }

    @Test func clonesFilesFoldersAndModes() throws {
        let source = try project()
        let destination = try TempTree("dst")
        let before = source.digest()
        let report = try walk(source, destination)
        #expect(report.files == 3)
        #expect(report.folders == 5)
        #expect(report.bytes == 6 + 9 + 5)
        #expect(destination.digest() == source.digest())
        #expect(source.digest() == before)
        #expect(destination.isFolder("empty"))
        var st = stat()
        #expect(stat(destination.full("src/main.swift"), &st) == 0)
        #expect(st.st_mode & 0o777 == 0o755)
    }

    @Test func linkToSSHFolderStaysALinkAndIsNeverFollowed() throws {
        let source = try project()
        // The target text names a path; the test never reads it.
        let target = "/Users/someone/.ssh"
        try source.link("keys", to: target)
        try source.link("relative", to: "../../outside")
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        #expect(report.links == 2)
        #expect(destination.isLink("keys"))
        #expect(destination.linkTarget("keys") == target)
        #expect(destination.linkTarget("relative") == "../../outside")
    }

    @Test func linkToAFolderInsideTheProjectIsNotFollowed() throws {
        let source = try project()
        try source.link("alias", to: source.full("src"))
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        #expect(destination.isLink("alias"))
        #expect(!destination.isFolder("alias"))
        #expect(report.files == 3)
    }

    @Test func linkWithAnExcludedWalkNameIsSkipped() throws {
        let source = try project()
        try source.link("node_modules", to: "/Users/someone/.ssh")
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        #expect(!destination.exists("node_modules"))
        #expect(report.skippedVMLocal == ["node_modules"])
    }

    @Test func skipsVMLocalFoldersAtAnyDepth() throws {
        let source = try project()
        for name in CloneWalk.defaultVMLocalNames {
            try source.write("\(name)/inner/file", "x")
            try source.write("packages/app/\(name)/file", "x")
        }
        try source.write("docs/target", "a file named target stays")
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        for name in CloneWalk.defaultVMLocalNames {
            #expect(!destination.exists(name))
            #expect(!destination.exists("packages/app/\(name)"))
        }
        #expect(destination.read("docs/target") == "a file named target stays")
        #expect(destination.isFolder("packages/app"))
        #expect(report.skippedVMLocal.count == CloneWalk.defaultVMLocalNames.count * 2)
        #expect(report.files == 4)
    }

    @Test func projectNamesReplaceTheDefaultList() throws {
        let source = try project()
        try source.write("node_modules/x", "kept now")
        try source.write("cache/x", "skipped")
        let destination = try TempTree("dst")
        _ = try walk(source, destination, CloneWalk(vmLocalNames: ["cache"]))
        #expect(destination.exists("node_modules/x"))
        #expect(!destination.exists("cache"))
    }

    @Test func skipsAndCountsSpecialFiles() throws {
        let source = try TempTree("src", short: true)
        try source.write("a", "x")
        #expect(mkfifo(source.full("pipe"), 0o600) == 0)
        let socketPath = source.full("sock")
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(socketPath.utf8CString)
            raw.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }.prefix(raw.count))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        defer { close(server) }
        #expect(bound == 0)
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        #expect(report.skippedSpecial == 2)
        #expect(report.files == 1)
        #expect(!destination.exists("pipe"))
        #expect(!destination.exists("sock"))
    }

    @Test func refusesMoreEntriesThanTheLimit() throws {
        let source = try TempTree("src")
        for index in 0..<10 { try source.write("f\(index)", "x") }
        let destination = try TempTree("dst")
        do {
            _ = try walk(source, destination, CloneWalk(maxEntries: 5))
            Issue.record("a walk above the limit was made")
        } catch let error as AviaryError {
            #expect(error.code == .capacity)
        }
    }

    @Test func copyModeCopiesAndReportsIt() throws {
        let source = try project()
        let destination = try TempTree("dst")
        let report = try walk(source, destination, CloneWalk(mode: .copyOnly))
        #expect(report.copied)
        #expect(destination.digest() == source.digest())
    }

    @Test func refusesACopyAboveTheSizeLimitAndNamesTheSize() throws {
        let source = try TempTree("src")
        try source.write("big", String(repeating: "x", count: 4000))
        let destination = try TempTree("dst")
        do {
            _ = try walk(source, destination, CloneWalk(maxCopyBytes: 1000, mode: .copyOnly))
            Issue.record("a copy above the limit was made")
        } catch let error as AviaryError {
            #expect(error.code == .capacity)
            #expect(error.message.contains("KB"))
        }
        #expect(destination.names("").isEmpty)
    }

    // MARK: Negative tests: the destination is never followed or overwritten

    @Test func aLinkAlreadyInTheDestinationIsNotWrittenThrough() throws {
        let victim = try TempTree("victim")
        try victim.write("file", "original")
        for mode in [CloneWalk.Mode.automatic, .copyOnly] {
            let source = try TempTree("src")
            try source.write("a.txt", "from the project")
            let destination = try TempTree("dst")
            try destination.link("a.txt", to: victim.full("file"))
            #expect(throws: AviaryError.self) {
                _ = try walk(source, destination, CloneWalk(mode: mode))
            }
            #expect(victim.read("file") == "original")
        }
    }

    @Test func aFolderAlreadyInTheDestinationIsRefused() throws {
        let source = try TempTree("src")
        try source.write("d/x", "x")
        let destination = try TempTree("dst")
        try destination.folder("d")
        #expect(throws: AviaryError.self) { _ = try walk(source, destination) }
    }

    // MARK: Removal helper

    @Test func removeTreeRemovesLinksWithoutFollowingThem() throws {
        let victim = try TempTree("victim")
        try victim.write("file", "keep")
        let tree = try TempTree("rm")
        try tree.write("a/b/c", "x")
        try tree.link("a/link", to: victim.path)
        try tree.folder("locked")
        chmod(tree.full("locked"), 0o500)
        let fd = tree.descriptor()
        defer { close(fd) }
        try DirOps.removeTree(parent: fd, name: "a")
        try DirOps.removeTree(parent: fd, name: "locked")
        #expect(!tree.exists("a"))
        #expect(!tree.exists("locked"))
        #expect(victim.read("file") == "keep")
    }

    // MARK: Review fixes (L4, L5)

    @Test func vmLocalNamesMatchWithoutRegardToCase() throws {
        let source = try TempTree("src")
        try source.write("Node_Modules/pkg/index.js", "x")
        try source.write("a/DERIVEDDATA/x", "x")
        try source.write("a/.VENV/x", "x")
        try source.write("keep.txt", "x")
        let destination = try TempTree("dst")
        let report = try walk(source, destination)
        #expect(report.skippedVMLocal.sorted() == ["Node_Modules", "a/.VENV", "a/DERIVEDDATA"])
        #expect(destination.names("") == ["a", "keep.txt"])
        #expect(destination.names("a").isEmpty)
    }

    @Test func aFolderListingStopsAtTheLimitWhileReading() throws {
        let tree = try TempTree()
        for index in 0..<12 { try tree.write("f\(index)", "x") }
        let fd = tree.descriptor()
        defer { close(fd) }
        var ignored = 0
        #expect(throws: AviaryError.self) {
            _ = try DirOps.names(of: fd, unreadable: &ignored, limit: 5)
        }
        #expect(try DirOps.names(of: fd, unreadable: &ignored, limit: 12).count == 12)
        #expect(DirOps.defaultFolderLimit == 1_000_000)
        let destination = try TempTree("dst")
        #expect(throws: AviaryError.self) {
            _ = try walk(tree, destination, CloneWalk(maxEntries: 5))
        }
    }
}
