import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

private struct FakeSystem: FolderSystem {
    var openCode: Int32 = 0
    var readCode: Int32 = 0

    func open(_ path: String) -> Int32 {
        if openCode != 0 {
            errno = openCode
            return -1
        }
        return Darwin.open("/dev/null", O_RDONLY)
    }
    func readEntries(_ fd: Int32, limit: Int) -> Int32 { readCode }
    func close(_ fd: Int32) { Darwin.close(fd) }
}

private func tempFolder() throws -> String {
    let path = NSTemporaryDirectory() + "aviary-folder-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

@Suite struct FolderAccessTests {
    @Test func readableFolderPasses() throws {
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for i in 0..<20 { FileManager.default.createFile(atPath: dir + "/f\(i)", contents: nil) }
        try FolderAccess.probe(dir)
    }

    @Test(arguments: [EPERM, EACCES])
    func deniedOpenIsRefused(code: Int32) {
        let path = "/Users/x/Documents/web"
        #expect {
            try FolderAccess.probe(
                path, homeFolder: "/Users/x", system: FakeSystem(openCode: code))
        } throws: { error in
            guard let e = error as? AviaryError else { return false }
            return e.code == .shareRefused && e.message.contains(path)
                && e.message.contains("Privacy & Security, Files and Folders")
                && e.message.contains("Documents")
        }
    }

    @Test func deniedReadIsRefused() {
        #expect {
            try FolderAccess.probe("/tmp/p", system: FakeSystem(readCode: EPERM))
        } throws: { error in
            (error as? AviaryError)?.code == .shareRefused
        }
    }

    @Test func modeZeroFolderIsRefused() throws {
        let dir = try tempFolder()
        defer {
            chmod(dir, 0o700)
            try? FileManager.default.removeItem(atPath: dir)
        }
        chmod(dir, 0)
        if geteuid() == 0 { return }
        #expect {
            try FolderAccess.probe(dir)
        } throws: { error in
            guard let e = error as? AviaryError else { return false }
            return e.code == .shareRefused && e.message.contains(dir)
        }
    }

    @Test func missingFolderKeepsItsError() throws {
        let path = NSTemporaryDirectory() + "aviary-missing-\(UUID().uuidString)"
        #expect {
            try FolderAccess.probe(path)
        } throws: { error in
            guard let e = error as? AviaryError else { return false }
            return e.code == .shareRefused && e.message.contains("does not exist")
        }
    }

    @Test func otherErrnoIsNotAPrivacyMessage() {
        let e = FolderAccess.error(for: EIO, path: "/tmp/p")
        #expect(e.code == .internal)
        #expect(!e.message.contains("Privacy"))
    }

    @Test func protectedPlaces() {
        let home = "/Users/x"
        #expect(FolderAccess.protectedKind(home + "/Desktop/a", homeFolder: home) != nil)
        #expect(FolderAccess.protectedKind(home + "/Downloads", homeFolder: home) != nil)
        #expect(
            FolderAccess.protectedKind(
                home + "/Library/Mobile Documents/com~apple~CloudDocs/p", homeFolder: home)
                == "iCloud Drive")
        #expect(FolderAccess.protectedKind("/Volumes/usb/p", homeFolder: home) != nil)
        #expect(FolderAccess.protectedKind(home + "/Projects/web", homeFolder: home) == nil)
        #expect(FolderAccess.protectedKind(home + "/DocumentsX", homeFolder: home) == nil)
    }
}
