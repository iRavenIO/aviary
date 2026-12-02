import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// How a test write gets its content.
enum SourceKind: String, CaseIterable, Sendable {
    case bytes
    case clone
    case copy
}

/// A checkpoint file outside the root with an extended attribute, as a write source.
final class SourceFile {
    let fd: Int32

    init(_ fx: SafeFSFixture, _ text: String, mode: mode_t = 0o644) throws {
        let path = fx.base + "/source-\(UUID().uuidString)"
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, mode)
        let value = Array("guest".utf8)
        precondition(setxattr(path, "org.example.guest", value, value.count, 0, 0) == 0)
        fd = Darwin.open(path, O_RDONLY)
        precondition(fd >= 0)
    }

    deinit {
        Darwin.close(fd)
    }
}

@Suite struct SafeFSWriteTests {
    static func write(
        _ root: ProjectRoot, _ fx: SafeFSFixture, _ kind: SourceKind, _ name: String,
        _ text: String, mode: mode_t, replacing: Bool, quarantine: Bool = false,
        fault: @escaping FaultPoint.Hook = { _, _ in nil }
    ) throws -> WriteOutcome {
        switch kind {
        case .bytes:
            return try root.atomicWrite(
                path(name), from: .bytes(Array(text.utf8)), mode: mode, replacing: replacing,
                quarantine: quarantine, fault: FaultPoint(fault))
        case .clone, .copy:
            // A source with setuid or setgid is never cloned (review A-10); see
            // SafeFSReviewFixTests for that case.
            let source = try SourceFile(fx, text, mode: 0o755)
            let noClone = kind == .copy
            let hook: FaultPoint.Hook = { call, shown in
                if noClone && call == .clone { return ENOTSUP }
                return fault(call, shown)
            }
            return try root.atomicWrite(
                path(name), from: .descriptor(source.fd), mode: mode, replacing: replacing,
                quarantine: quarantine, fault: FaultPoint(hook))
        }
    }

    static func attribute(_ path: String, _ name: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = getxattr(path, name, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        guard count >= 0 else { return nil }
        return String(decoding: buffer.prefix(count), as: UTF8.self)
    }

    // MARK: Atomic write

    @Test(arguments: SourceKind.allCases)
    func writesNewAndReplacesExisting(_ kind: SourceKind) throws {
        let fx = try SafeFSFixture()
        try fx.folder("d")
        try fx.file("d/old", "old")
        let root = try fx.open()
        let made = try Self.write(root, fx, kind, "d/new", "fresh", mode: 0o644, replacing: false)
        #expect(made.cloned == (kind == .clone))
        #expect(fx.read("d/new") == "fresh")
        _ = try Self.write(root, fx, kind, "d/old", "agent", mode: 0o600, replacing: true)
        #expect(fx.read("d/old") == "agent")
        #expect(fx.mode("d/old") == 0o600)
        #expect(fx.names("d") == [Array("new".utf8), Array("old".utf8)])
        // A clone or copy carries none of the source's attributes.
        #expect(Self.attribute(fx.rootPath + "/d/new", "org.example.guest") == nil)
        #expect(Self.attribute(fx.rootPath + "/d/new", "com.apple.quarantine") == nil)
    }

    @Test func newNameThatExistsRefuses() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "mine")
        let root = try fx.open()
        #expect(throws: SafeFSError.exists(path: "f")) {
            try root.atomicWrite(path("f"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
        #expect(fx.read("f") == "mine")
        #expect(fx.names() == [Array("f".utf8)])
    }

    @Test(arguments: SourceKind.allCases)
    func setuidSetgidAndStickyAreStripped(_ kind: SourceKind) throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        _ = try Self.write(root, fx, kind, "tool", "#!/bin/sh\n", mode: 0o6755, replacing: false)
        #expect(fx.mode("tool") == 0o755)
        _ = try Self.write(root, fx, kind, "dir-like", "x", mode: 0o1777, replacing: false)
        #expect(fx.mode("dir-like") == 0o777)
    }

    @Test func setModeKeepsOnlyPermissionBits() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "x")
        let root = try fx.open()
        try root.setMode(path("f"), 0o4755)
        #expect(fx.mode("f") == 0o755)
        let file = try root.openRegular(path("f"))
        try file.setMode(0o2644)
        #expect(fx.mode("f") == 0o644)
    }

    @Test(arguments: SourceKind.allCases)
    func quarantineIsSetWhenAsked(_ kind: SourceKind) throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        _ = try Self.write(
            root, fx, kind, "run.sh", "#!/bin/sh\n", mode: 0o755, replacing: false,
            quarantine: true)
        let value = Self.attribute(fx.rootPath + "/run.sh", "com.apple.quarantine")
        #expect(value?.hasPrefix("0081;") == true)
        #expect(value?.hasSuffix(";Aviary;") == true)
        try fx.file("later", "x")
        try root.openRegular(path("later")).setQuarantine()
        #expect(Self.attribute(fx.rootPath + "/later", "com.apple.quarantine") != nil)
    }

    /// A failure at every write call leaves the old file as it was and no temporary file.
    @Test(arguments: SourceKind.allCases)
    func failureAtEachPointLeavesTheOldFile(_ kind: SourceKind) throws {
        let probe = try SafeFSFixture()
        try probe.file("f", "old")
        let recorder = FaultRecorder()
        let hook = recorder.fault.hook!
        _ = try Self.write(
            try probe.open(), probe, kind, "f", String(repeating: "n", count: 3 << 20),
            mode: 0o755, replacing: true, quarantine: true, fault: hook)
        // In copy mode the clone is refused before the recorder sees it.
        let calls = recorder.calls
        #expect(calls.contains(.fsync) && calls.contains(.rename) && calls.contains(.fchmod))
        #expect(calls.contains(.setxattr))
        #expect(calls.contains(.removexattr) == (kind == .clone))
        #expect(calls.contains(.write) == (kind != .clone))
        #expect(calls.count >= 5)

        for index in 0..<calls.count {
            let fx = try SafeFSFixture()
            try fx.file("f", "old")
            chmod(fx.rootPath + "/f", 0o640)
            let failing = FaultRecorder(failAt: index, code: ENOSPC)
            let root = try fx.open()
            do {
                _ = try Self.write(
                    root, fx, kind, "f", String(repeating: "n", count: 3 << 20), mode: 0o755,
                    replacing: true, quarantine: true, fault: failing.fault.hook!)
                Issue.record("write did not fail at \(recorder.calls[index]) (\(index))")
            } catch let error as SafeFSError {
                #expect(error.aviaryError.code == .capacity, "\(error)")
            }
            #expect(fx.names() == [Array("f".utf8)], "after \(recorder.calls[index])")
            #expect(fx.read("f") == "old")
            #expect(fx.mode("f") == 0o640)
        }
    }

    @Test func failureOfANewFileLeavesNothing() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        for call in [SafeFSCall.createTemporary, .write, .fchmod, .fsync, .rename] {
            #expect(throws: SafeFSError.system(call: call.rawValue, path: "n", errno: EIO)) {
                try root.atomicWrite(
                    path("n"), from: .bytes([1, 2, 3]), mode: 0o644, replacing: false,
                    fault: FaultPoint { seen, _ in seen == call ? EIO : nil })
            }
            #expect(fx.names().isEmpty)
        }
    }

    @Test func sourceThatIsNotRegularRefuses() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        let dir = Darwin.open(fx.outside, O_RDONLY | O_DIRECTORY)
        defer { Darwin.close(dir) }
        #expect(throws: SafeFSError.notRegular(path: "x")) {
            try root.atomicWrite(path("x"), from: .descriptor(dir), mode: 0o644, replacing: false)
        }
        #expect(fx.names().isEmpty)
    }

    // MARK: Removal

    @Test func unlinkAndRemoveFolder() throws {
        let fx = try SafeFSFixture()
        try fx.folder("d/full")
        try fx.file("d/full/f", "x")
        try fx.folder("d/empty")
        let root = try fx.open()
        #expect(throws: SafeFSError.system(call: "rename", path: "d/full/f", errno: EIO)) {
            try root.unlinkFile(path("d/full/f"), fault: FaultPoint { _, _ in EIO })
        }
        #expect(fx.read("d/full/f") == "x")
        // A failed unlink of the name moved aside puts the file back.
        #expect(throws: SafeFSError.system(call: "unlink", path: "d/full/f", errno: EIO)) {
            try root.unlinkFile(
                path("d/full/f"), fault: FaultPoint { call, _ in call == .unlink ? EIO : nil })
        }
        #expect(fx.read("d/full/f") == "x")
        #expect(fx.names("d/full") == [Array("f".utf8)])
        #expect(throws: SafeFSError.notEmpty(path: "d/full")) {
            try root.removeFolder(path("d/full"))
        }
        #expect(throws: SafeFSError.notAFolder(part: "d/full/f")) {
            try root.removeFolder(path("d/full/f"))
        }
        try root.unlinkFile(path("d/full/f"))
        try root.removeFolder(path("d/full"))
        try root.removeFolder(path("d/empty"))
        #expect(fx.names("d").isEmpty)
        #expect(throws: SafeFSError.missing(part: "d/gone")) { try root.unlinkFile(path("d/gone")) }
    }

    @Test func removeFolderRefusesALinkToAFolder() throws {
        let fx = try SafeFSFixture()
        #expect(symlink(fx.outside, fx.rootPath + "/l") == 0)
        let root = try fx.open()
        #expect(throws: SafeFSError.symlink(part: "l")) { try root.removeFolder(path("l")) }
        #expect(FileManager.default.fileExists(atPath: fx.outside))
    }

    // MARK: Undo copy

    @Test(arguments: [false, true])
    func copyOutChecksTheHash(_ noClone: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.folder("a")
        try fx.file("a/f", "keep me")
        let root = try fx.open()
        let expected = try root.sha256(path("a/f"))
        let fault = FaultPoint { call, _ in noClone && call == .clone ? ENOTSUP : nil }
        let hash = try root.copyOut(
            path("a/f"), toFolder: fx.outside, as: "1", expected: expected, fault: fault)
        #expect(hash == expected)
        #expect(fx.read("1", in: fx.outside) == "keep me")
        #expect(throws: SafeFSError.self) {
            try root.copyOut(path("a/f"), toFolder: fx.outside, as: "1", fault: fault)
        }
        #expect(fx.read("1", in: fx.outside) == "keep me")
    }

    @Test func copyOutRefusesAChangedSourceAndBadNames() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "now")
        let root = try fx.open()
        #expect(throws: SafeFSError.hashMismatch(path: "f")) {
            try root.copyOut(
                path("f"), toFolder: fx.outside, as: "c",
                expected: String(repeating: "0", count: 64))
        }
        #expect(throws: SafeFSError.self) {
            try root.copyOut(path("f"), toFolder: fx.outside, as: "a/b")
        }
        #expect(throws: SafeFSError.self) {
            try root.copyOut(path("f"), toFolder: fx.outside, as: "..")
        }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: fx.outside)) == [])
    }

    @Test func copyOutFailureLeavesNoCopy() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", String(repeating: "z", count: 100_000))
        let root = try fx.open()
        for call in [SafeFSCall.clone, .fsync] {
            #expect(throws: SafeFSError.self) {
                try root.copyOut(
                    path("f"), toFolder: fx.outside, as: "c",
                    fault: FaultPoint { seen, _ in seen == call ? ENOSPC : nil })
            }
            #expect((try? FileManager.default.contentsOfDirectory(atPath: fx.outside)) == [])
        }
        for call in [SafeFSCall.createTemporary, .write, .fsync] {
            #expect(throws: SafeFSError.self) {
                try root.copyOut(
                    path("f"), toFolder: fx.outside, as: "c",
                    fault: FaultPoint { seen, _ in
                        seen == .clone ? ENOTSUP : (seen == call ? ENOSPC : nil)
                    })
            }
            #expect((try? FileManager.default.contentsOfDirectory(atPath: fx.outside)) == [])
        }
        #expect(fx.read("f")?.count == 100_000)
    }

    @Test func diskFullMapsToCapacity() {
        let full = SafeFSError.system(call: "write", path: "f", errno: ENOSPC)
        #expect(full.aviaryError.code == .capacity)
        #expect(SafeFSError.collision(path: "a", existing: "A").aviaryError.code == .conflict)
        #expect(
            SafeFSError.system(call: "write", path: "f", errno: EIO).aviaryError.code == .internal)
    }
}
