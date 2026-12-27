import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import GRDB

/// What a VM boots from, by the Runs column of the status table.
public enum ImageBootChoice: Sendable, Equatable {
    /// Boot from `image`: a Golden Image version, or the base image for a project with no image
    /// section. A version that is not Ready comes with its warning.
    case boot(image: Image, warning: ImageRunWarning?)
    /// A build is running and no version exists yet: wait for it (Building, none).
    case waitForBuild
    /// No version exists and none is building: start the build and wait for it (Missing).
    case startBuildAndWait
    /// The run cannot start (Build failed with no version, or no base image).
    case fail(message: String)
}

/// The image versions on disk and the choice of the version a VM boots from.
///
/// Folders: a Golden Image version lives in `images/project/<image-id>/`, a base image version
/// in `images/base/<base-id>/`, each holding `disk.raw` and
/// `manifest.json`. The `path` column holds that folder relative to the data folder.
// Spec is silent on whether `path` is absolute. It is kept relative to the data folder, so the
// folder can move with `storage.root` without rewriting rows.
public struct ImageStore: Sendable {
    public let folder: DataFolder

    public init(folder: DataFolder) {
        self.folder = folder
    }

    // MARK: Paths

    /// The `path` of a Golden Image version: `images/project/<image-id>`.
    public static func relativePath(of id: ImageID) -> String { "images/project/\(id.rawValue)" }

    /// The `path` of a base image version: `images/base/<base-id>`.
    public static func relativePath(of id: BaseImageID) -> String { "images/base/\(id.rawValue)" }

    /// The `path` of a custom image version: `images/custom/<cimg-id>`.
    public static func relativePath(of id: CustomImageID) -> String {
        "images/custom/\(id.rawValue)"
    }

    /// The `path` of any image version.
    public static func relativePath(of id: AnyImageID) -> String {
        switch id {
        case .golden(let id): relativePath(of: id)
        case .base(let id): relativePath(of: id)
        case .custom(let id): relativePath(of: id)
        }
    }

    /// The folder of a version, from its id.
    public func versionFolder(_ id: AnyImageID) -> URL {
        switch id {
        case .golden(let id): folder.projectImageFolder(id)
        case .base(let id): folder.baseImageFolder(id)
        case .custom(let id): folder.customImageFolder(id)
        }
    }

    /// The folder of `image`. Refuses a `path` that leaves the data folder or does not belong
    /// to the image's own id, so a damaged row can never point a boot or a delete elsewhere.
    /// An `images` row is a base or a project image: a row with a custom image id is refused,
    /// so base or project retention can never reach `images/custom/`.
    public func versionFolder(of image: Image) throws(AviaryError) -> URL {
        guard let id = AnyImageID(rawValue: image.id) else {
            throw AviaryError(.invalidState, message: "\"\(image.id)\" is not an image id.")
        }
        if case .custom = id {
            throw AviaryError(
                .invalidState,
                message: "The image row \(image.id) has the id of a golden image, which no image "
                    + "row may have.")
        }
        guard image.path == Self.relativePath(of: id) else {
            throw AviaryError(
                .invalidState,
                message: "The image \(image.id) records the folder \"\(image.path)\", which is "
                    + "not its own.")
        }
        return versionFolder(id)
    }

    /// The RAW disk of `image`.
    public func disk(of image: Image) throws(AviaryError) -> URL {
        try versionFolder(of: image).appendingPathComponent(
            VMManager.diskFileName, isDirectory: false)
    }

    /// True when the folder of `image` exists and holds its disk as a plain file. A version
    /// whose folder is gone, or whose row names a folder that is not its own, cannot be used.
    public func hasDisk(_ image: Image) -> Bool {
        guard let disk = try? disk(of: image) else { return false }
        var info = stat()
        return lstat(disk.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// In the caller's write transaction: the newest version of `line` with
    /// `key` that is `ready` or `superseded` and whose disk is still in its folder becomes
    /// current. Returns it, with `current` and `state` as now stored, or nil when there is none.
    /// A version in state `deleting` or with no folder is never reused.
    public func reuseVersion(
        _ db: GRDB.Database, withKey key: String, in line: ImageLine
    ) throws -> Image? {
        for candidate in try db.reusableImages(withKey: key, in: line) where hasDisk(candidate) {
            if !candidate.current { try db.activateImage(id: candidate.id) }
            var image = candidate
            image.current = true
            image.state = .ready
            return image
        }
        return nil
    }

    // MARK: Install and delete

    /// Moves a finished build folder into place as version `id` and seals it.
    /// The build folder must hold only `disk.raw` and `manifest.json`, already written.
    ///
    /// The folder is sealed and then moved. A folder with `uchg` cannot be renamed, so
    /// the folder is moved first, within the same volume, and sealed in its new place. Nothing
    /// lists the version before its row is written in the activation transaction, and the
    /// restart sweep deletes a version folder that has no row, so a crash between the two steps
    /// leaves nothing half sealed in use.
    public func install(buildFolder: URL, as id: AnyImageID) throws(AviaryError) -> URL {
        let target = versionFolder(id)
        let parent = target.deletingLastPathComponent()
        var info = stat()
        if lstat(target.path, &info) == 0 {
            throw AviaryError(.conflict, message: "The image folder \(id.rawValue) already exists.")
        }
        if mkdir(parent.path, 0o700) != 0, errno != EEXIST {
            throw Self.failure("create \(parent.lastPathComponent)")
        }
        guard rename(buildFolder.path, target.path) == 0 else {
            throw Self.failure("move the build folder to \(id.rawValue)")
        }
        do {
            try DiskOps.seal(folder: target)
        } catch {
            try? DiskOps.deleteFolder(at: target)
            throw error
        }
        return target
    }

    /// Deletes the folder of a version, sealed or not. A folder that is gone already is fine.
    public func deleteVersionFolder(of image: Image) throws(AviaryError) {
        try DiskOps.deleteFolder(at: versionFolder(of: image))
    }

    /// The real disk use of a file in bytes (allocated blocks, so holes do not count).
    public static func allocatedBytes(of file: URL) -> Int64? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return nil }
        return Int64(info.st_blocks) * 512
    }

    // MARK: Boot choice

    /// The version a VM of one project and agent boots from (Runs column).
    ///
    /// - Parameters:
    ///   - report: the status of the project's image (`ImageStatusReport.evaluate`).
    ///   - hasImageSection: false for a project with no image section of its own. Such a
    ///     project uses the base image and nothing is built.
    ///   - base: the current base image version of the project's agent, if one exists.
    public static func bootChoice(
        report: ImageStatusReport?, hasImageSection: Bool, base: Image?
    ) -> ImageBootChoice {
        guard hasImageSection else {
            guard let base, base.state == .ready else {
                return .fail(message: noBaseMessage)
            }
            return .boot(image: base, warning: nil)
        }
        guard let report else { return .fail(message: noBaseMessage) }
        switch report.run {
        case .use(let imageID, let warning):
            guard let current = report.current, current.id == imageID else {
                return .fail(message: "The image \(imageID) is not recorded as current.")
            }
            return .boot(image: current, warning: warning)
        case .waitForBuild:
            return .waitForBuild
        case .startBuildAndWait:
            return .startBuildAndWait
        case .fail(let message):
            return .fail(message: message)
        }
    }

    /// The message when no base image exists for the agent.
    public static let noBaseMessage =
        "No base image is built for this agent yet, so no VM can start. Build it first: "
        + "aviary image build"

    /// The message when the database lists the base image `image` but its files are gone. Such an image counts as missing everywhere.
    public static func goneMessage(_ image: Image) -> String {
        "The files of the base image \(image.id) are gone, so no VM can start from it. "
            + "Build it again: \(buildCommand(agentId: image.agentId))"
    }

    /// The command that builds the image of an agent, and its base when that is missing.
    public static func buildCommand(agentId: String?) -> String {
        "aviary image build" + (agentId.map { " --agent \($0)" } ?? "")
    }

    /// The version a VM of `projectId` and `agentId` boots from, read from the database.
    ///
    /// - Parameters:
    ///   - image: the project's image section with defaults applied, or nil when the project has
    ///     no image section.
    ///   - guest: the guest binary the next build would install, for the image key.
    ///   - maxAgeDays: `images.maxAgeDays`.
    public func bootChoice(
        database: AviaryDatabase, projectId: String, agentId: String, image: EffectiveImage?,
        guest: GuestBinary, maxAgeDays: Int, now: EpochMicroseconds
    ) async throws(AviaryError) -> ImageBootChoice {
        let baseName = image?.base ?? EffectiveImage.linuxBase
        let line = ImageLine.project(projectId: projectId, agentId: agentId, guest: .linux)
        let read: (Image?, [Image], [ImageBuild], [VM])
        do {
            read = try await database.read { db in
                let base = try db.currentImage(
                    in: .base(baseDefinition: baseName, agentId: agentId, guest: .linux))
                let versions = try db.images(in: line)
                let builds = try db.imageBuilds(in: line)
                return (base, versions, builds, try db.vmsLeftRunning())
            }
        } catch {
            throw Self.mapped(error, "read the image versions")
        }
        let (base, listed, builds, vms) = read
        // A version whose files are gone is missing, whatever its row says.
        let versions = listed.filter { hasDisk($0) }
        guard let image else {
            if let base, base.state == .ready, !hasDisk(base) {
                return .fail(message: Self.goneMessage(base))
            }
            return Self.bootChoice(report: nil, hasImageSection: false, base: base)
        }
        guard let base, let digest = Self.plainDigest(base.digest) else {
            return Self.bootChoice(report: nil, hasImageSection: true, base: nil)
        }
        let key = try ImageKey.compute(
            ImageKey.Inputs(
                image: image, baseImageDigest: digest, guestBinarySHA256: guest.sha256))
        let report = ImageStatusReport.evaluate(
            versions: versions, builds: builds, currentKey: key, maxAgeDays: maxAgeDays, now: now,
            vms: vms)
        return Self.bootChoice(report: report, hasImageSection: true, base: base)
    }

    /// A disk digest as 64 hex characters. Accepts a `sha256:` prefix, as the CLI does.
    public static func plainDigest(_ digest: String?) -> String? {
        guard var text = digest else { return nil }
        if text.hasPrefix("sha256:") { text = String(text.dropFirst(7)) }
        return ContentHash.isSHA256Hex(text) ? text : nil
    }

    static func mapped(_ error: any Error, _ action: String) -> AviaryError {
        if let error = error as? AviaryError { return error }
        return AviaryError(.internal, message: "Aviary could not \(action): \(error)")
    }

    private static func failure(_ action: String) -> AviaryError {
        AviaryError(
            .internal, message: "Aviary could not \(action): \(String(cString: strerror(errno))).")
    }
}
