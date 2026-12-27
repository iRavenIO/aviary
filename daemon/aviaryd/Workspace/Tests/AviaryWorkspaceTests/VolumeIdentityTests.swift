import Foundation
import Testing

@testable import AviaryWorkspace

/// The volume of a project folder is named by its UUID.
struct VolumeIdentityTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func twoFoldersOfOneVolumeHaveOneUUID() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        let uuid = try #require(VolumeIdentity.uuid(ofFolder: one.path))
        #expect(VolumeIdentity.uuid(ofFolder: two.path) == uuid)
        let system = try one.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        #expect(system == uuid)
    }

    @Test func whatIsNotAPlainFolderHasNone() throws {
        let one = try folder()
        defer { try? FileManager.default.removeItem(at: one) }
        #expect(VolumeIdentity.uuid(ofFolder: one.path + "/missing") == nil)
        let file = one.appendingPathComponent("file")
        try Data("x".utf8).write(to: file)
        #expect(VolumeIdentity.uuid(ofFolder: file.path) == nil)
        // The last part is not followed, though its target is a folder with a UUID.
        let link = one.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: one)
        #expect(VolumeIdentity.uuid(ofFolder: link.path) == nil)
    }

    @Test func aVolumeWithoutAUUIDGivesNone() {
        #expect(VolumeIdentity.uuid(ofFolder: "/dev") == nil)
    }
}
