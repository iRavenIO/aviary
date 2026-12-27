import AviaryKit
import Foundation
import Testing

@testable import AviaryWorkspace

/// The scan below a share root reads many names in one call: nothing may be left out.
@Suite struct FolderScanTests {
    private static func world() throws -> (base: URL, forbidden: ForbiddenFolders) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-scan-\(UUID().uuidString)")
        for name in ["home", "home/project", "config", "data"] {
            try FileManager.default.createDirectory(
                at: base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        return (
            base,
            ForbiddenFolders(
                homeFolder: base.appendingPathComponent("home").path,
                configRoot: base.appendingPathComponent("config").path,
                dataFolder: base.appendingPathComponent("data").path, systemFolders: [])
        )
    }

    private static func file(_ url: URL) throws { try Data().write(to: url) }

    private static func refusal(
        _ path: String, _ forbidden: ForbiddenFolders, limit: Int = ShareRoot.defaultScanLimit
    ) -> String? {
        do {
            try ShareRoot.open(path: path, forbidden: forbidden, scanLimit: limit).close()
            return nil
        } catch {
            return (error as? AviaryError)?.message ?? "\(error)"
        }
    }

    /// Far more names than one call returns: every folder among them is listed, and only those.
    @Test func everyFolderAmongManyEntriesIsListed() throws {
        let (base, _) = try Self.world()
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appendingPathComponent("home/project")
        let long = String(repeating: "n", count: 90)
        for i in 0..<4000 { try Self.file(project.appendingPathComponent("\(i)-\(long)")) }
        for i in 0..<50 {
            try FileManager.default.createDirectory(
                at: project.appendingPathComponent("d\(i)"), withIntermediateDirectories: false)
        }
        try FileManager.default.createSymbolicLink(
            at: project.appendingPathComponent("link"), withDestinationURL: base)
        let fd = open(project.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        var reader = FolderReader(limit: 10_000)
        // Twice on one descriptor: the second read starts at the first entry again.
        for round in 1...2 {
            let folders = try reader.folders(in: fd)
            #expect(Set(folders) == Set((0..<50).map { "d\($0)" }))
            #expect(reader.count == 4051 * round)
        }
    }

    /// The limit counts every entry of the whole tree, and the refusal says what to do.
    @Test func aTreeAboveTheLimitSaysWhatToDo() throws {
        let (base, forbidden) = try Self.world()
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appendingPathComponent("home/project")
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Self.file(project.appendingPathComponent("a"))
        try Self.file(project.appendingPathComponent("sub/b"))
        #expect(Self.refusal(project.path, forbidden, limit: 3) == nil)
        let message = try #require(Self.refusal(project.path, forbidden, limit: 2))
        #expect(
            message.hasSuffix(
                "/home/project has more than 2 files and folders. "
                    + "Choose the folder of one project inside it."))
        #expect(ShareRoot.defaultScanLimit == 1_000_000)
    }

    /// A check that nobody waits for ends, and refuses: it never passes half done.
    @Test func aStoppedScanRefuses() throws {
        let (base, forbidden) = try Self.world()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("home/project").path
        let stop: @Sendable () -> Bool = { true }
        let message = FolderScanStop.$requested.withValue(stop) {
            return Self.refusal(path, forbidden)
        }
        #expect(message?.contains("was not checked to the end") == true)
    }

    /// Security negative test: no free descriptor refuses the share; a folder is never skipped.
    @Test func aFolderThatCannotBeOpenedRefuses() throws {
        let (base, forbidden) = try Self.world()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("home/project").path
        try FileManager.default.createDirectory(
            atPath: path + "/sub", withIntermediateDirectories: false)
        for code in [EMFILE, ENFILE, EIO] {
            for name in ["sub", ".", ".."] {
                let fault: @Sendable (String) -> Int32? = { $0 == name ? code : nil }
                let message = FolderOpen.$fault.withValue(fault) {
                    return Self.refusal(path, forbidden)
                }
                #expect(message?.contains("can't be") == true, "\(name) \(code)")
            }
        }
        for code in [ENOENT, EACCES, EPERM] {
            let fault: @Sendable (String) -> Int32? = { $0 == "sub" ? code : nil }
            let message = FolderOpen.$fault.withValue(fault) {
                return Self.refusal(path, forbidden)
            }
            #expect(message == nil, "\(code)")
        }
    }

    /// 300 checks refused in the middle of a read leave no descriptor open.
    @Test func refusedChecksLeaveNoDescriptorOpen() throws {
        let (base, forbidden) = try Self.world()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("home/project").path
        for name in ["a", "b"] { try Self.file(URL(fileURLWithPath: path + "/" + name)) }
        for _ in 0..<300 {
            #expect(Self.refusal(path, forbidden, limit: 1) != nil)
        }
        // Only the descriptors on this test's own folder: other tests run beside this one.
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let own = base.lastPathComponent
        let open = (0..<Int32(getdtablesize())).filter { fd in
            fcntl(fd, F_GETPATH, &buffer) == 0
                && String(decoding: buffer.prefix { $0 != 0 }.map { UInt8($0) }, as: UTF8.self)
                    .contains(own)
        }
        #expect(open.isEmpty, "\(open.count) descriptors left open")
    }
}
