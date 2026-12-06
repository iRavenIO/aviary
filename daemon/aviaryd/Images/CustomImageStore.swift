import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import GRDB

/// A project as the custom image store knows it: its id and its canonical root.
public struct CustomImageProject: Sendable, Equatable {
    public var id: String
    /// The canonical (`realpath`) project root.
    public var path: String

    public init(id: String, path: String) {
        self.id = id
        self.path = path
    }
}

/// One version as listed, with whether a run or a VM uses it now.
public struct CustomImageListing: Sendable, Equatable {
    public var image: CustomImage
    public var inUse: Bool

    public init(image: CustomImage, inUse: Bool) {
        self.image = image
        self.inUse = inUse
    }
}

/// What a run start does with custom images (premium plan, phase E, 1.13).
public enum CustomImagePick: Sendable, Equatable {
    /// Boot from this version.
    case use(CustomImage, disk: URL)
    /// No custom image applies (choice `none`, or none exists): use the existing chain.
    case none
    /// A version applies but may not be used here (another project path, no disk): the run goes
    /// on with the existing chain and shows this one line.
    case skipped(String)
    /// The run fails with this message (a tag no version has).
    case fail(String)
}

/// The golden images a person prepares by hand (premium plan, phase E, 1.3 and 1.6 to 1.8).
/// In code they are custom images: rows of `custom_images`, folders in `images/custom/`.
///
/// The daemon trusts no client: every tag, root and id is checked here again before any SQL or
/// file work, and a row's folder must be its own id's folder before a boot or a delete uses it.
public struct CustomImageStore: Sendable {
    /// The project id recorded for a canonical folder, or nil when no project is recorded for
    /// it. The daemon passes `ProjectLookup.find(folder:in:)`.
    public typealias ProjectFinder = @Sendable (String) -> String?
    /// True while an image session clones `id` (an Edit), so a Delete waits.
    public typealias SourceInUse = @Sendable (CustomImageID) -> Bool

    public let folder: DataFolder
    public let database: AviaryDatabase
    private let findProject: ProjectFinder
    private let sourceInUse: SourceInUse

    public init(
        folder: DataFolder, database: AviaryDatabase, findProject: @escaping ProjectFinder,
        sourceInUse: @escaping SourceInUse = { _ in false }
    ) {
        self.folder = folder
        self.database = database
        self.findProject = findProject
        self.sourceInUse = sourceInUse
    }

    private var images: ImageStore { ImageStore(folder: folder) }

    // MARK: Project path (1.7)

    /// The registered project whose root is `root`. Refuses, before any file work: text over
    /// 1024 bytes, text with NUL and a relative path; a root that is itself a symlink or not a
    /// folder; a folder no project records; and a folder inside a project that is not its root.
    public func resolveProject(root: String) async throws(AviaryError) -> CustomImageProject {
        try CustomImageLimits.checkProjectRoot(root)
        var info = stat()
        guard lstat(root, &info) == 0 else {
            throw AviaryError(.notFound, message: "The project folder does not exist.")
        }
        guard (info.st_mode & S_IFMT) != S_IFLNK else {
            throw AviaryError(
                .invalidState, message: "The project folder is a symbolic link. Give its real path."
            )
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AviaryError(.invalidState, message: "The project folder is not a folder.")
        }
        guard let canonical = Self.canonicalPath(root) else {
            throw AviaryError(
                .invalidState, message: "Aviary could not resolve the project folder.")
        }
        guard let id = findProject(canonical) else {
            throw AviaryError(.notFound, message: "No project is recorded for this folder.")
        }
        let recorded: Project?
        do {
            recorded = try await database.read { db in try db.project(id: id) }
        } catch {
            throw ImageStore.mapped(error, "read the project")
        }
        // Spec is silent on a folder inside a project: a golden image belongs to the project
        // root, so only the root itself is accepted; the path check of a run compares roots.
        guard let recorded, Self.canonicalPath(recorded.path) == canonical else {
            throw AviaryError(
                .invalidState, message: "This folder is not the root folder of its project.")
        }
        return CustomImageProject(id: id, path: canonical)
    }

    /// `realpath` of `path`, or nil when it cannot be resolved.
    public static func canonicalPath(_ path: String) -> String? {
        guard !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Folders

    /// The folder of `image`. Refuses a row whose `path` is not `images/custom/<its id>`, so a
    /// damaged row can never point a boot or a delete elsewhere.
    public func versionFolder(of image: CustomImage) throws(AviaryError) -> URL {
        guard image.path == ImageStore.relativePath(of: image.id) else {
            throw AviaryError(
                .invalidState,
                message: "The golden image \(image.id) records the folder \"\(image.path)\", "
                    + "which is not its own.")
        }
        return folder.customImageFolder(image.id)
    }

    /// The RAW disk of `image`.
    public func disk(of image: CustomImage) throws(AviaryError) -> URL {
        try versionFolder(of: image).appendingPathComponent(
            VMManager.diskFileName, isDirectory: false)
    }

    /// True when the folder of `image` is a real folder holding its disk as a plain file.
    public func hasDisk(_ image: CustomImage) -> Bool {
        guard let disk = try? disk(of: image) else { return false }
        var info = stat()
        guard lstat(disk.deletingLastPathComponent().path, &info) == 0,
            (info.st_mode & S_IFMT) == S_IFDIR
        else { return false }
        return lstat(disk.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    // MARK: Install (1.12, steps 4 and 5)

    /// Moves a sealed-to-be build folder into `images/custom/<id>/`, seals it, and inserts the
    /// row with the version of 1.5 in one write transaction. `row.path` and `row.state` are set
    /// here. The tag and the 20-version limit are checked before any file is moved; the insert
    /// checks them again. When the insert fails the installed folder is deleted again.
    @discardableResult
    public func install(
        buildFolder: URL, row: CustomImage, mode: CustomImageVersionMode, sourceMinor: Int? = nil
    ) async throws(AviaryError) -> CustomImage {
        if let tag = row.tag { _ = try CustomImageTag.parse(tag) }
        try CustomImageLimits.checkAgentId(row.agentId)
        let disk = buildFolder.appendingPathComponent(VMManager.diskFileName, isDirectory: false)
        var info = stat()
        guard lstat(disk.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw AviaryError(.invalidState, message: "The session folder holds no disk.")
        }
        let count: Int
        do {
            count = try await database.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM custom_images WHERE projectId = ? AND agentId = ?",
                    arguments: [row.projectId, row.agentId]) ?? 0
            }
        } catch {
            throw ImageStore.mapped(error, "count the golden images")
        }
        guard count < CustomImage.maxVersionsPerAgent else {
            throw AviaryError(
                .capacity,
                message: "This project and agent already have \(CustomImage.maxVersionsPerAgent) "
                    + "golden images. Delete one before you create another.")
        }
        var stored = row
        stored.path = ImageStore.relativePath(of: row.id)
        stored.state = .ready
        let target = try images.install(buildFolder: buildFolder, as: .custom(row.id))
        do {
            let pending = stored
            return try await database.write { db in
                try db.insertCustomImage(pending, mode: mode, sourceMinor: sourceMinor)
            }
        } catch {
            try? DiskOps.deleteFolder(at: target)
            throw ImageStore.mapped(error, "record the golden image")
        }
    }

    // MARK: List

    /// Every version, newest first, filtered by project and agent when given.
    public func list(projectId: String? = nil, agentId: String? = nil) async throws(AviaryError)
        -> [CustomImageListing]
    {
        do {
            return try await database.read { db in
                let rows = try CustomImage.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM custom_images
                        WHERE (? IS NULL OR projectId = ?) AND (? IS NULL OR agentId = ?)
                        ORDER BY projectId, agentId, major DESC, minor DESC, patch DESC
                        """,
                    arguments: [projectId, projectId, agentId, agentId])
                return try rows.map { image in
                    CustomImageListing(image: image, inUse: try Self.isUsed(db, image))
                }
            }
        } catch {
            throw ImageStore.mapped(error, "list the golden images")
        }
    }

    // MARK: Tag

    /// Throws `.conflict` when another series of the project and agent holds `tag` (1.6). A
    /// session checks it before its Create changes anything; the insert checks it again in its
    /// transaction, so a tag taken in between is still refused.
    public func checkTagFree(_ tag: String, projectId: String, agentId: String)
        async throws(AviaryError)
    {
        do {
            try await database.read { db in
                try db.requireCustomImageTagFree(
                    tag, projectId: projectId, agentId: agentId, minor: nil)
            }
        } catch {
            throw ImageStore.mapped(error, "check the tag")
        }
    }

    /// Renames the tag of the series of `id`; nil or empty removes it. The tag is checked before
    /// any SQL.
    public func renameTag(id: CustomImageID, newTag: String?) async throws(AviaryError) {
        let tag = (newTag?.isEmpty ?? true) ? nil : newTag
        if let tag { _ = try CustomImageTag.parse(tag) }
        do {
            try await database.write { db in try db.renameCustomImageTag(id: id, newTag: tag) }
        } catch {
            throw ImageStore.mapped(error, "rename the tag")
        }
    }

    // MARK: Delete (1.8)

    /// Deletes a version: refused while a run, a VM or a session uses it. Marks the row
    /// `deleting`, clears `uchg`, removes the folder, then the row. A row whose folder is not its
    /// own, a folder that is a link and a disk that is not a plain file are refused before any
    /// change.
    public func delete(id: CustomImageID) async throws(AviaryError) {
        let found: CustomImage?
        do {
            found = try await database.read { db in try db.customImage(id: id) }
        } catch {
            throw ImageStore.mapped(error, "read the golden image")
        }
        guard let image = found else {
            throw AviaryError(.notFound, message: "The golden image \(id) does not exist.")
        }
        let target = try versionFolder(of: image)
        try Self.requirePlainFolder(target)
        let sourceUsed = sourceInUse(id)
        let marked: Bool
        do {
            marked = try await database.write { db -> Bool in
                guard let current = try db.customImage(id: id) else {
                    throw AviaryError(.notFound, message: "The golden image \(id) does not exist.")
                }
                guard !sourceUsed, try !Self.isUsed(db, current) else { return false }
                try db.markCustomImageDeleting(id: id)
                return true
            }
        } catch {
            throw ImageStore.mapped(error, "mark the golden image for deletion")
        }
        guard marked else {
            throw AviaryError(
                .conflict,
                message: "The golden image \(image.versionText) is in use. Stop the run or the "
                    + "session that uses it, then delete it.")
        }
        try DiskOps.deleteFolder(at: target)
        do {
            try await database.write { db in try db.deleteCustomImageRow(id: id) }
        } catch {
            throw ImageStore.mapped(error, "delete the row of the golden image")
        }
    }

    // MARK: Restart sweep (section 6, open after E5)

    /// Removes the folders of `images/custom/` that have no row: a crash between the install and
    /// the row insert leaves one. Returns the names removed. Every folder whose id has a row,
    /// in any state, is kept. Never follows a link: `images` and `images/custom` must be real
    /// folders, an entry whose name is not a custom image id is left alone, and an entry that is
    /// not a real folder (a link among them) is never followed or removed.
    public func sweepFoldersWithoutRow() async throws(AviaryError) -> [String] {
        var info = stat()
        for parent in [folder.images, folder.customImages] {
            guard lstat(parent.path, &info) == 0 else {
                if errno == ENOENT { return [] }
                throw AviaryError(.internal, message: "Cannot look at \(parent.lastPathComponent).")
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw AviaryError(
                    .invalidState,
                    message: "\(parent.path) is not a real folder, so its golden images were not "
                        + "swept.")
            }
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.customImages.path)
        } catch {
            throw AviaryError(.internal, message: "Cannot read the golden image folders: \(error)")
        }
        let candidates = names.sorted().compactMap { name -> CustomImageID? in
            guard let id = CustomImageID(rawValue: name), id.rawValue == name else { return nil }
            let entry = folder.customImageFolder(id)
            var entryInfo = stat()
            guard lstat(entry.path, &entryInfo) == 0, (entryInfo.st_mode & S_IFMT) == S_IFDIR
            else { return nil }
            return id
        }
        guard !candidates.isEmpty else { return [] }
        let known: Set<String>
        do {
            known = try await database.read { db in
                Set(try String.fetchAll(db, sql: "SELECT id FROM custom_images"))
            }
        } catch {
            throw ImageStore.mapped(error, "read the golden images")
        }
        var removed: [String] = []
        for id in candidates where !known.contains(id.rawValue) {
            // `deleteFolder` looks at the entry again without following it.
            try DiskOps.deleteFolder(at: folder.customImageFolder(id))
            removed.append(id.rawValue)
        }
        return removed
    }

    /// Throws unless `target` is gone or a real folder whose `disk.raw`, when present, is a
    /// plain file.
    private static func requirePlainFolder(_ target: URL) throws(AviaryError) {
        var info = stat()
        guard lstat(target.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AviaryError(
                .invalidState,
                message: "The folder of the golden image was changed outside Aviary: it is not "
                    + "a folder.")
        }
        let disk = target.appendingPathComponent(VMManager.diskFileName, isDirectory: false)
        if lstat(disk.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG {
            throw AviaryError(
                .invalidState,
                message: "The disk of the golden image was changed outside Aviary: it is not a "
                    + "plain file.")
        }
    }

    /// True when an active run records `image`, or an active run of its project and agent has
    /// no image recorded yet and may be about to clone it (the `activeRunsHold` pattern), or a VM
    /// that is not stopped boots from it.
    static func isUsed(_ db: GRDB.Database, _ image: CustomImage) throws -> Bool {
        let runs =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM runs
                    WHERE state IN ('queued', 'starting', 'running', 'paused')
                      AND (imageId = ? OR (imageId IS NULL AND projectId = ? AND agentId = ?))
                    """, arguments: [image.id.rawValue, image.projectId, image.agentId]) ?? 0
        let vms =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM vms WHERE state <> 'stopped' AND imageId = ?",
                arguments: [image.id.rawValue]) ?? 0
        return runs > 0 || vms > 0
    }

    // MARK: Choose (1.13)

    /// The custom image a run of `project` and `agentId` boots from. With `tag`, the newest ready
    /// version of that tag's series, or `.fail` when none has it. Without, the stored choice:
    /// `none` gives `.none`, `tag:<t>` works as a given tag, `newest` (or no choice) the newest
    /// ready version or `.none`. A version found must have been made for the project's current
    /// canonical root and still hold its disk, else `.skipped` with one line. The lookup is
    /// filtered by project and agent, so another project's tag is never found.
    public func choose(
        project: CustomImageProject, agentId: String, tag: String?,
        choice: CustomImageStoredChoice? = nil
    ) async throws(AviaryError) -> CustomImagePick {
        if let tag { _ = try CustomImageTag.parse(tag) }
        if case .tag(let stored)? = choice { _ = try CustomImageTag.parse(stored) }
        let found: (CustomImage?, String?)
        do {
            found = try await database.read { db -> (CustomImage?, String?) in
                var wanted = tag
                if wanted == nil {
                    switch try choice
                        ?? db.customImageChoice(projectId: project.id, agentId: agentId)
                    {
                    case .none: return (nil, nil)
                    case .newest: wanted = nil
                    case .tag(let stored): wanted = stored
                    }
                }
                let image = try db.newestCustomImage(
                    projectId: project.id, agentId: agentId, tag: wanted)
                return (image, wanted)
            }
        } catch {
            throw ImageStore.mapped(error, "read the golden images")
        }
        let (image, wanted) = found
        guard let image else {
            if let wanted {
                return .fail("No golden image has the tag \(wanted) for this project and agent.")
            }
            return .none
        }
        guard image.projectId == project.id, image.agentId == agentId,
            image.projectPath == project.path
        else {
            return .skipped(
                "The golden image \(image.versionText) was made for another folder, so this run "
                    + "does not use it.")
        }
        guard hasDisk(image), let disk = try? disk(of: image) else {
            return .skipped(
                "The golden image \(image.versionText) has no disk in its folder, so this run "
                    + "does not use it.")
        }
        return .use(image, disk: disk)
    }
}
