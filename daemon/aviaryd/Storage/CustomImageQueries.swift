import AviaryKit
import Foundation
import GRDB

// The `custom_images` and `custom_image_choices` tables of migration 8 (premium plan, phase E,
// 1.4 and 1.5). Every function runs in the caller's transaction: call it inside
// `AviaryDatabase.write` or `read`. Every value is bound, never spliced into SQL, and every tag
// is checked here again before any SQL runs: the daemon trusts no client.

/// The state of a custom image version.
public enum CustomImageState: String, Sendable, Codable, CaseIterable {
    case ready, deleting
}

/// How a new version is numbered (1.5).
public enum CustomImageVersionMode: String, Sendable, Codable, CaseIterable {
    /// A new minor series: minor = highest minor + 1, patch = 0. The first image is `v0.0.1`.
    case new
    /// A change of an image of one minor series: patch = highest patch of that minor + 1. The
    /// tag of the series is kept.
    case edit
}

/// A golden image prepared by hand: one row of `custom_images`.
public struct CustomImage: Sendable, Equatable {
    public var id: CustomImageID
    public var projectId: String
    /// The canonical project root when the image was created.
    public var projectPath: String
    public var agentId: String
    public var guest: GuestOS
    public var baseImageId: String
    /// The custom image an Edit started from, else nil.
    public var sourceImageId: CustomImageID?
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var tag: String?
    /// The sha256 of `disk.raw`.
    public var digest: String
    public var sizeBytes: Int64
    /// The version folder.
    public var path: String
    public var state: CustomImageState
    public var createdAt: EpochMicroseconds
    /// The build id of the session, for the log.
    public var buildId: String
    public var manifest: RecordJSON?

    /// `major`, `minor` and `patch` are set by `insertCustomImage`; the values given here are
    /// replaced.
    public init(
        id: CustomImageID, projectId: String, projectPath: String, agentId: String,
        guest: GuestOS = .linux, baseImageId: String, sourceImageId: CustomImageID? = nil,
        major: Int = 0, minor: Int = 0, patch: Int = 0, tag: String? = nil, digest: String,
        sizeBytes: Int64, path: String, state: CustomImageState = .ready,
        createdAt: EpochMicroseconds, buildId: String, manifest: RecordJSON? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.projectPath = projectPath
        self.agentId = agentId
        self.guest = guest
        self.baseImageId = baseImageId
        self.sourceImageId = sourceImageId
        self.major = major
        self.minor = minor
        self.patch = patch
        self.tag = tag
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.path = path
        self.state = state
        self.createdAt = createdAt
        self.buildId = buildId
        self.manifest = manifest
    }

    /// The version as shown: `v0.MINOR.PATCH`.
    public var versionText: String { "v\(major).\(minor).\(patch)" }
}

/// Which custom image a run of a project and agent uses, as stored in
/// `custom_image_choices.choice`: `newest`, `none` or `tag:<tag>`. No row means `newest`.
public enum CustomImageStoredChoice: Sendable, Equatable {
    case newest
    case none
    case tag(String)

    /// Parses the stored text. Nil for anything else, also for `tag:` with a tag that 1.6
    /// refuses.
    public init?(rawValue: String) {
        switch rawValue {
        case "newest": self = .newest
        case "none": self = .none
        default:
            guard rawValue.hasPrefix("tag:") else { return nil }
            let tag = String(rawValue.dropFirst(4))
            guard CustomImageTagRule.isValid(tag) else { return nil }
            self = .tag(tag)
        }
    }

    public var rawValue: String {
        switch self {
        case .newest: "newest"
        case .none: "none"
        case .tag(let tag): "tag:\(tag)"
        }
    }
}

/// The tag rule of 1.6, as the store checks it: `^[a-z0-9][a-z0-9._-]{0,31}$` and no `..`.
/// ASCII only, so 1 to 32 bytes; no `/`, no space, no NUL, no upper case.
public enum CustomImageTagRule {
    /// The longest tag, in bytes.
    public static let maxBytes = 32

    public static func isValid(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        guard (1...maxBytes).contains(bytes.count) else { return false }
        func lowerOrDigit(_ byte: UInt8) -> Bool {
            (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
        }
        guard lowerOrDigit(bytes[0]) else { return false }
        for byte in bytes.dropFirst()
        where !(lowerOrDigit(byte) || byte == 0x2E || byte == 0x5F || byte == 0x2D) {
            return false
        }
        return !tag.contains("..")
    }

    /// Throws `.configInvalid` for a tag the rule refuses. The message does not repeat the tag.
    static func check(_ tag: String) throws {
        guard isValid(tag) else {
            throw AviaryError(
                .configInvalid,
                message:
                    "A golden image tag must be 1 to 32 characters of a to z, 0 to 9, '.', '_' or '-', start with a letter or digit, and hold no '..'."
            )
        }
    }
}

extension CustomImage: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "custom_images"

    /// The most versions one project and agent may have (1.8). Images are made by hand; there
    /// is no automatic retention.
    public static let maxVersionsPerAgent = 20

    public init(row: Row) throws {
        let idText: String = try row.decode(forColumn: "id")
        guard let id = CustomImageID(rawValue: idText) else {
            throw StoredColumn.invalid(row, "id", "is not a cimg_ id")
        }
        var source: CustomImageID?
        if let text = try row.decode(String?.self, forColumn: "sourceImageId") {
            guard let parsed = CustomImageID(rawValue: text) else {
                throw StoredColumn.invalid(row, "sourceImageId", "is not a cimg_ id")
            }
            source = parsed
        }
        self.init(
            id: id,
            projectId: try row.decode(forColumn: "projectId"),
            projectPath: try row.decode(forColumn: "projectPath"),
            agentId: try row.decode(forColumn: "agentId"),
            guest: try StoredColumn.raw(GuestOS.self, row, "guest"),
            baseImageId: try row.decode(forColumn: "baseImageId"),
            sourceImageId: source,
            major: try row.decode(forColumn: "major"),
            minor: try row.decode(forColumn: "minor"),
            patch: try row.decode(forColumn: "patch"),
            tag: try row.decode(forColumn: "tag"),
            digest: try row.decode(forColumn: "digest"),
            sizeBytes: try row.decode(forColumn: "sizeBytes"),
            path: try row.decode(forColumn: "path"),
            state: try StoredColumn.raw(CustomImageState.self, row, "state"),
            createdAt: try row.decode(forColumn: "createdAt"),
            buildId: try row.decode(forColumn: "buildId"),
            manifest: try StoredColumn.json(RecordJSON.self, row, "manifest")
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.rawValue
        container["projectId"] = projectId
        container["projectPath"] = projectPath
        container["agentId"] = agentId
        container["guest"] = guest.rawValue
        container["baseImageId"] = baseImageId
        container["sourceImageId"] = sourceImageId?.rawValue
        container["major"] = major
        container["minor"] = minor
        container["patch"] = patch
        container["tag"] = tag
        container["digest"] = digest
        container["sizeBytes"] = sizeBytes
        container["path"] = path
        container["state"] = state.rawValue
        container["createdAt"] = createdAt
        container["buildId"] = buildId
        container["manifest"] = try StoredColumn.json(manifest)
    }
}

extension GRDB.Database {
    // MARK: Custom images

    public func customImage(id: CustomImageID) throws -> CustomImage? {
        try CustomImage.fetchOne(self, key: id.rawValue)
    }

    /// Every version of a project and agent, newest first, in any state.
    public func customImages(projectId: String, agentId: String) throws -> [CustomImage] {
        try CustomImage.fetchAll(
            self,
            sql: """
                SELECT * FROM custom_images WHERE projectId = ? AND agentId = ?
                ORDER BY major DESC, minor DESC, patch DESC
                """,
            arguments: [projectId, agentId])
    }

    /// The newest `ready` version of a project and agent, highest (minor, patch); with a tag,
    /// the newest of that tag's series. Nil when there is none. Throws `.configInvalid` for a
    /// tag that 1.6 refuses, before any SQL.
    public func newestCustomImage(projectId: String, agentId: String, tag: String? = nil) throws
        -> CustomImage?
    {
        if let tag { try CustomImageTagRule.check(tag) }
        return try CustomImage.fetchOne(
            self,
            sql: """
                SELECT * FROM custom_images
                WHERE projectId = ? AND agentId = ? AND state = 'ready' AND (? IS NULL OR tag = ?)
                ORDER BY major DESC, minor DESC, patch DESC LIMIT 1
                """,
            arguments: [projectId, agentId, tag, tag])
    }

    /// Inserts a version and returns the row as stored. The number is picked here, inside the
    /// caller's write transaction, so two Creates never get the same version; the UNIQUE index
    /// backs it (1.5).
    ///
    /// - `.new`: minor = highest minor + 1, patch = 0, the given tag; with no image yet `v0.0.1`.
    /// - `.edit`: minor = `sourceMinor`, patch = highest patch of that minor + 1, and the tag of
    ///   that series (the given tag is not used).
    ///
    /// Throws `.configInvalid` for a tag that 1.6 refuses or an Edit with no `sourceMinor`,
    /// `.notFound` for an Edit of a minor with no version, `.conflict` for a tag another series
    /// of the project and agent holds, and `.capacity` when the project and agent already have
    /// 20 versions.
    @discardableResult
    public func insertCustomImage(
        _ image: CustomImage, mode: CustomImageVersionMode, sourceMinor: Int? = nil
    ) throws -> CustomImage {
        var row = image
        if let tag = row.tag { try CustomImageTagRule.check(tag) }
        let key: StatementArguments = [row.projectId, row.agentId]
        let count =
            try Int.fetchOne(
                self, sql: "SELECT COUNT(*) FROM custom_images WHERE projectId = ? AND agentId = ?",
                arguments: key) ?? 0
        guard count < CustomImage.maxVersionsPerAgent else {
            throw AviaryError(
                .capacity,
                message:
                    "This project and agent already have \(CustomImage.maxVersionsPerAgent) golden images. Delete one before you create another."
            )
        }
        row.major = 0
        switch mode {
        case .new:
            let highest = try Int.fetchOne(
                self,
                sql: "SELECT MAX(minor) FROM custom_images WHERE projectId = ? AND agentId = ?",
                arguments: key)
            if let highest {
                row.minor = highest + 1
                row.patch = 0
            } else {
                row.minor = 0
                row.patch = 1
            }
            if let tag = row.tag {
                try requireTagFree(tag, projectId: row.projectId, agentId: row.agentId, minor: nil)
            }
        case .edit:
            guard let sourceMinor else {
                throw AviaryError(
                    .configInvalid,
                    message: "An edit of a golden image needs the version it starts from.")
            }
            let series = try Row.fetchOne(
                self,
                sql: """
                    SELECT MAX(patch) AS patch, MAX(tag) AS tag, COUNT(*) AS n FROM custom_images
                    WHERE projectId = ? AND agentId = ? AND minor = ?
                    """,
                arguments: key + [sourceMinor])
            let rows: Int = series?["n"] ?? 0
            guard rows > 0, let highest: Int = series?["patch"] else {
                throw AviaryError(
                    .notFound, message: "The golden image series v0.\(sourceMinor) does not exist.")
            }
            row.minor = sourceMinor
            row.patch = highest + 1
            row.tag = series?["tag"]
        }
        try row.insert(self)
        return row
    }

    /// Gives every version of the series of `id` (its minor) the tag `newTag`; nil or empty
    /// removes the tag. Throws `.notFound` for an unknown id, `.configInvalid` for a tag that
    /// 1.6 refuses and `.conflict` for a tag another series holds.
    public func renameCustomImageTag(id: CustomImageID, newTag: String?) throws {
        let tag = (newTag?.isEmpty ?? true) ? nil : newTag
        if let tag { try CustomImageTagRule.check(tag) }
        guard let image = try customImage(id: id) else {
            throw AviaryError(.notFound, message: "The golden image \(id) does not exist.")
        }
        if let tag {
            try requireTagFree(
                tag, projectId: image.projectId, agentId: image.agentId, minor: image.minor)
        }
        try execute(
            sql: """
                UPDATE custom_images SET tag = ?
                WHERE projectId = ? AND agentId = ? AND major = ? AND minor = ?
                """,
            arguments: [tag, image.projectId, image.agentId, image.major, image.minor])
    }

    /// Marks a version `deleting`, the first step of a Delete (1.8). Throws `.notFound` for an
    /// unknown id.
    public func markCustomImageDeleting(id: CustomImageID) throws {
        try execute(
            sql: "UPDATE custom_images SET state = 'deleting' WHERE id = ?",
            arguments: [id.rawValue])
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The golden image \(id) does not exist.")
        }
    }

    /// Removes the row of a version, the last step of a Delete. Only a version marked
    /// `deleting` is removed, so a row never goes before its folder. Throws `.notFound` for an
    /// unknown id and `.invalidState` for a version not marked `deleting`.
    public func deleteCustomImageRow(id: CustomImageID) throws {
        guard let image = try customImage(id: id) else {
            throw AviaryError(.notFound, message: "The golden image \(id) does not exist.")
        }
        guard image.state == .deleting else {
            throw AviaryError(
                .invalidState,
                message: "The golden image \(id) is not being deleted, so its row stays.")
        }
        try execute(sql: "DELETE FROM custom_images WHERE id = ?", arguments: [id.rawValue])
    }

    // MARK: Choices

    /// The stored choice of a project and agent; `newest` when none is stored.
    public func customImageChoice(projectId: String, agentId: String) throws
        -> CustomImageStoredChoice
    {
        guard
            let text = try String.fetchOne(
                self,
                sql: "SELECT choice FROM custom_image_choices WHERE projectId = ? AND agentId = ?",
                arguments: [projectId, agentId])
        else { return .newest }
        guard let choice = CustomImageStoredChoice(rawValue: text) else {
            throw AviaryError(
                .internal, message: "A database row is damaged: column choice is not a choice.")
        }
        return choice
    }

    /// Stores the choice of a project and agent. Throws `.configInvalid` for a tag that 1.6
    /// refuses.
    public func setCustomImageChoice(
        _ choice: CustomImageStoredChoice, projectId: String, agentId: String
    ) throws {
        if case .tag(let tag) = choice { try CustomImageTagRule.check(tag) }
        try execute(
            sql: """
                INSERT INTO custom_image_choices (projectId, agentId, choice) VALUES (?, ?, ?)
                ON CONFLICT (projectId, agentId) DO UPDATE SET choice = excluded.choice
                """,
            arguments: [projectId, agentId, choice.rawValue])
    }

    /// Throws `.conflict` when a series other than `minor` of the project and agent holds the
    /// tag (1.6: a tag names one minor series).
    private func requireTagFree(_ tag: String, projectId: String, agentId: String, minor: Int?)
        throws
    {
        let taken =
            try Int.fetchOne(
                self,
                sql: """
                    SELECT COUNT(*) FROM custom_images
                    WHERE projectId = ? AND agentId = ? AND tag = ? AND (? IS NULL OR minor <> ?)
                    """,
                arguments: [projectId, agentId, tag, minor, minor]) ?? 0
        guard taken == 0 else {
            throw AviaryError(
                .conflict,
                message: "Another golden image series of this project and agent has the tag \(tag)."
            )
        }
    }
}
