import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// A fresh temporary folder standing in for the home folder. Never the real one.
func makeTemporaryHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aviary-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

func modeOf(_ url: URL) -> mode_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return 0 }
    return info.st_mode & 0o7777
}

@Suite struct DataFolderTests {
    @Test func defaultRootUnderInjectedHome() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(folder.root.path == home.path + "/Library/Application Support/Aviary")
        #expect(folder.root.path.hasPrefix(home.path))
    }

    @Test func createsFoldersWithMode0700() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(modeOf(folder.root) == 0o700)
        #expect(modeOf(folder.blobs) == 0o700)
        #expect(modeOf(folder.logs) == 0o700)

        var output = ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/stat")
        process.arguments = ["-f", "%Lp", folder.root.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "700")
    }

    @Test func tightensLooseExistingFolder() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = DataFolder.resolveRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        chmod(root.path, 0o755)
        _ = try DataFolder.open(home: home)
        #expect(modeOf(root) == 0o700)
    }

    @Test func storageRootOverrides() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("elsewhere/data").path
        let folder = try DataFolder.open(home: home, storageRoot: custom)
        #expect(folder.root.path == custom)
        #expect(modeOf(folder.blobs) == 0o700)
    }

    @Test func tildeAndRelativeRootsUseInjectedHome() throws {
        let home = URL(fileURLWithPath: "/nonexistent-home", isDirectory: true)
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "~/x/y").path == "/nonexistent-home/x/y"
        )
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "rel").path == "/nonexistent-home/rel")
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "").path
                == "/nonexistent-home/Library/Application Support/Aviary")
    }

    @Test func refusesSymbolicLinkRoot() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let real = home.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        do {
            _ = try DataFolder.open(home: home, storageRoot: link.path)
            Issue.record("a symbolic link root was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test func refusesSymbolicLinkSubfolder() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = DataFolder.resolveRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let elsewhere = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("blobs"), withDestinationURL: elsewhere)
        #expect(throws: AviaryError.self) { try DataFolder.open(home: home) }
    }

    @Test func refusesFileInPlaceOfRoot() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("afile")
        try Data("x".utf8).write(to: file)
        #expect(throws: AviaryError.self) {
            try DataFolder.open(home: home, storageRoot: file.path)
        }
    }

    @Test func openingTwiceIsHarmless() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try DataFolder.open(home: home)
        let second = try DataFolder.open(home: home)
        #expect(first == second)
    }

    // MARK: Folders of the image and VM work (M1 task 4)

    @Test func createsTheImageAndVMFoldersWithMode0700() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        for url in [
            folder.downloads, folder.images, folder.baseImages, folder.projectImages,
            folder.buildingImages, folder.vms,
        ] {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue, "\(url.path)")
            #expect(modeOf(url) == 0o700, "\(url.path)")
        }
        #expect(folder.buildingImages.lastPathComponent == ".building")
        #expect(folder.baseImages.deletingLastPathComponent() == folder.images)
    }

    @Test func openingTwiceKeepsWhatIsInsideTheFolders() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let marker = folder.vms.appendingPathComponent("vm-001", isDirectory: true)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        _ = try DataFolder.open(home: home)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func refusesSymbolicLinkInPlaceOfAnImageFolder() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = DataFolder.resolveRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let elsewhere = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("vms"), withDestinationURL: elsewhere)
        #expect(throws: AviaryError.self) { try DataFolder.open(home: home) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test func foldersOfOneImageOneBuildAndOneVMSitInTheRightPlace() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let generator = ULIDGenerator()
        let base = BaseImageID(generator: generator)
        let image = ImageID(generator: generator)
        let build = BuildID(generator: generator)
        #expect(
            folder.baseImageFolder(base)
                == folder.baseImages.appendingPathComponent(base.rawValue, isDirectory: true))
        #expect(
            folder.projectImageFolder(image)
                == folder.projectImages.appendingPathComponent(image.rawValue, isDirectory: true))
        #expect(
            folder.buildFolder(build)
                == folder.buildingImages.appendingPathComponent(build.rawValue, isDirectory: true))
        #expect(
            try folder.vmFolder("vm-018")
                == folder.vms.appendingPathComponent("vm-018", isDirectory: true))
        for bad in ["../x", "vm-1/../..", "", "vm-1", "/etc"] {
            #expect(throws: AviaryError.self) { try folder.vmFolder(VMID(rawValue: bad)) }
        }
    }

    @Test func timeMachineExclusionCoversVMsImagesAndDownloadsOnly() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let seen = Mutex2<[String]>([])
        try folder.excludeFromTimeMachine { url in seen.append(url.path) }
        #expect(
            seen.value.sorted()
                == [folder.downloads.path, folder.images.path, folder.vms.path].sorted())
        #expect(!seen.value.contains(folder.blobs.path))
        #expect(!seen.value.contains(folder.root.path))
    }

    @Test func openDoesNotCallTimeMachine() throws {
        // `open` has no parameter for the exclusion call, so it cannot run tmutil. This test
        // pins that: the data folder of a test carries no exclusion attribute.
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let size = getxattr(
            folder.vms.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0)
        #expect(size == -1)
    }

    @Test func aFailingExclusionIsReported() throws {
        struct Refused: Error {}
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(throws: Refused.self) { try folder.excludeFromTimeMachine { _ in throw Refused() } }
    }
}

/// A tiny lock-protected box for the exclusion callback, which must be Sendable.
final class Mutex2<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
}

extension Mutex2 where Value == [String] {
    func append(_ item: String) { lock.withLock { stored.append(item) } }
}
