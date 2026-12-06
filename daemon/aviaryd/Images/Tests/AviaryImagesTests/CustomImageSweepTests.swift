import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import Testing

@testable import AviaryImages

/// The restart sweep of `images/custom/` (premium plan E4e): a folder with no row goes, every
/// folder with a row stays, and no link is ever followed or removed.
@Suite struct CustomImageSweepTests {
    private static let generator = ULIDGenerator()

    private func entries(_ harness: CustomImageStoreTests.Harness) -> Set<String> {
        Set(
            (try? FileManager.default.contentsOfDirectory(
                atPath: harness.folder.customImages.path)) ?? [])
    }

    @Test func aFolderWithNoRowGoesAndAFolderWithARowStays() async throws {
        let harness = try await CustomImageStoreTests.Harness()
        let kept = try await harness.install()
        let orphan = CustomImageID(generator: Self.generator)
        let orphanFolder = harness.folder.customImageFolder(orphan)
        try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
        try Data([1]).write(to: orphanFolder.appendingPathComponent(VMManager.diskFileName))
        // A sealed orphan, as a crash right after the install leaves it.
        try DiskOps.seal(folder: orphanFolder)

        let removed = try await harness.store.sweepFoldersWithoutRow()
        let left = entries(harness)
        let again = try await harness.store.sweepFoldersWithoutRow()
        await harness.remove()

        #expect(removed == [orphan.rawValue])
        #expect(left == [kept.id.rawValue])
        #expect(again.isEmpty)
    }

    @Test func aRowBeingDeletedKeepsItsFolder() async throws {
        let harness = try await CustomImageStoreTests.Harness()
        let image = try await harness.install()
        try await harness.database.write { db in try db.markCustomImageDeleting(id: image.id) }
        let removed = try await harness.store.sweepFoldersWithoutRow()
        let left = entries(harness)
        await harness.remove()
        #expect(removed.isEmpty)
        #expect(left == [image.id.rawValue])
    }

    /// Negative: a link named like a custom image id, a link with another name and a folder
    /// with another name are never followed or removed; what they point at is untouched.
    @Test func linksAndForeignNamesAreNeverFollowedOrRemoved() async throws {
        let harness = try await CustomImageStoreTests.Harness()
        let outside = harness.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let bait = outside.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: bait)
        try FileManager.default.createDirectory(
            at: harness.folder.customImages, withIntermediateDirectories: true)
        let linkId = CustomImageID(generator: Self.generator)
        try FileManager.default.createSymbolicLink(
            at: harness.folder.customImageFolder(linkId), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: harness.folder.customImages.appendingPathComponent("not-an-id"),
            withDestinationURL: outside)
        try FileManager.default.createDirectory(
            at: harness.folder.customImages.appendingPathComponent("img_notcustom"),
            withIntermediateDirectories: true)

        let removed = try await harness.store.sweepFoldersWithoutRow()
        let left = entries(harness)
        let baitLeft = FileManager.default.fileExists(atPath: bait.path)
        await harness.remove()

        #expect(removed.isEmpty)
        #expect(left == [linkId.rawValue, "not-an-id", "img_notcustom"])
        #expect(baitLeft)
    }

    /// Negative: `images/custom` replaced by a link to a folder that holds an id-named folder.
    /// The sweep refuses and the folder outside stays.
    @Test func aLinkedStoreFolderIsNeverLeftThrough() async throws {
        let harness = try await CustomImageStoreTests.Harness()
        let outside = harness.home.appendingPathComponent("outside", isDirectory: true)
        let victim = outside.appendingPathComponent(
            CustomImageID(generator: Self.generator).rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: harness.folder.customImages)
        try FileManager.default.createDirectory(
            at: harness.folder.images, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: harness.folder.customImages, withDestinationURL: outside)

        var refused = false
        do {
            _ = try await harness.store.sweepFoldersWithoutRow()
        } catch {
            refused = true
        }
        let victimLeft = FileManager.default.fileExists(atPath: victim.path)
        await harness.remove()

        #expect(refused)
        #expect(victimLeft)
    }
}
