import AviaryKit
import Foundation
import GRDB

// What M1 asks of the `images` and `image_builds` tables (spec 13.10). Every function runs in
// the caller's transaction: call it inside `AviaryDatabase.write` or `read`.

/// Which line of images a version belongs to: one project and agent, or one base definition
/// and agent. A project image and a base image never share a line.
public struct ImageLine: Sendable, Equatable {
    public var kind: ImageKind
    public var projectId: String?
    public var agentId: String?
    public var baseDefinition: String?
    public var guest: GuestOS

    public init(
        kind: ImageKind, projectId: String? = nil, agentId: String?, baseDefinition: String? = nil,
        guest: GuestOS
    ) {
        self.kind = kind
        self.projectId = projectId
        self.agentId = agentId
        self.baseDefinition = baseDefinition
        self.guest = guest
    }

    /// The line of a Golden Image.
    public static func project(projectId: String, agentId: String, guest: GuestOS) -> ImageLine {
        ImageLine(kind: .project, projectId: projectId, agentId: agentId, guest: guest)
    }

    /// The line of a base image.
    public static func base(baseDefinition: String, agentId: String, guest: GuestOS) -> ImageLine {
        ImageLine(kind: .base, agentId: agentId, baseDefinition: baseDefinition, guest: guest)
    }

    /// The WHERE clause that selects this line. `IS` matches NULL as well as a value.
    var predicate: (sql: String, arguments: StatementArguments) {
        (
            "kind = ? AND projectId IS ? AND agentId IS ? AND baseDefinition IS ? AND guest = ?",
            [kind.rawValue, projectId, agentId, baseDefinition, guest.rawValue]
        )
    }
}

extension ImageLine {
    /// The line an image sits on.
    public init(of image: Image) {
        self.init(
            kind: image.kind, projectId: image.projectId, agentId: image.agentId,
            baseDefinition: image.baseDefinition, guest: image.guest)
    }
}

extension GRDB.Database {
    // MARK: Images

    public func image(id: String) throws -> Image? {
        try Image.fetchOne(self, key: id)
    }

    /// The current version of a line, or nil when there is none.
    public func currentImage(in line: ImageLine) throws -> Image? {
        let (clause, arguments) = line.predicate
        return try Image.fetchOne(
            self, sql: "SELECT * FROM images WHERE \(clause) AND current = 1", arguments: arguments)
    }

    /// Every version of a line, newest first.
    public func images(in line: ImageLine) throws -> [Image] {
        let (clause, arguments) = line.predicate
        return try Image.fetchAll(
            self, sql: "SELECT * FROM images WHERE \(clause) ORDER BY version DESC",
            arguments: arguments)
    }

    /// The version number the next build of a line gets: one more than the highest so far.
    /// Spec spells no rule for the number; versions of a line count up from 1.
    public func nextImageVersion(in line: ImageLine) throws -> Int {
        let (clause, arguments) = line.predicate
        let highest = try Int.fetchOne(
            self, sql: "SELECT MAX(version) FROM images WHERE \(clause)", arguments: arguments)
        return (highest ?? 0) + 1
    }

    /// The versions of a line with this image key that may become current again, newest first
    /// (spec 8.4 step 1: "a Ready version with that key ... becomes current"). These are the
    /// versions in state `ready` or `superseded`; both count as Ready (spec 8.6). A version in
    /// state `deleting` is never one. The caller still checks that the version's folder exists.
    public func reusableImages(withKey key: String, in line: ImageLine) throws -> [Image] {
        let (clause, arguments) = line.predicate
        return try Image.fetchAll(
            self,
            sql: """
                SELECT * FROM images WHERE \(clause) AND imageKey = ?
                AND state IN ('ready', 'superseded')
                ORDER BY version DESC
                """,
            arguments: arguments + [key])
    }

    /// Makes version `id` the current one of its line and marks the version that was current
    /// `superseded`, in the caller's transaction. Either both changes are kept or, when the
    /// transaction is rolled back, neither. A `superseded` version becomes `ready` again, so a
    /// configuration changed back reuses its earlier version (spec 8.4 step 1).
    ///
    /// `betweenSteps` runs after the old version is demoted and before the new one is promoted.
    /// Tests use it to cut the activation in the middle.
    ///
    /// Throws `.notFound` for an unknown id and `.invalidState` for a version being deleted.
    public func activateImage(id: String, betweenSteps: (() throws -> Void)? = nil) throws {
        guard let image = try image(id: id) else {
            throw AviaryError(.notFound, message: "The image \(id) does not exist.")
        }
        guard image.state == .ready || image.state == .superseded else {
            throw AviaryError(
                .invalidState,
                message: "The image \(id) is \(image.state.rawValue), so it cannot become current.")
        }
        let (clause, arguments) = ImageLine(of: image).predicate
        try execute(
            sql:
                "UPDATE images SET current = 0, state = 'superseded' WHERE \(clause) AND current = 1 AND id <> ?",
            arguments: arguments + [id])
        try betweenSteps?()
        try execute(
            sql: "UPDATE images SET current = 1, state = 'ready' WHERE id = ?", arguments: [id])
    }

    // MARK: Builds

    public func imageBuild(id: String) throws -> ImageBuild? {
        try ImageBuild.fetchOne(self, key: id)
    }

    /// Builds in one state, oldest start first (queued builds, which have no start, by id).
    public func imageBuilds(in state: BuildState) throws -> [ImageBuild] {
        try ImageBuild.fetchAll(
            self,
            sql: "SELECT * FROM image_builds WHERE state = ? ORDER BY COALESCE(startedAt, 0), id",
            arguments: [state.rawValue])
    }

    /// The builds that say `running`. At start-up every one of them was cut by a dead daemon:
    /// no build runs while the daemon is down (ruling Q15).
    public func runningImageBuilds() throws -> [ImageBuild] {
        try imageBuilds(in: .running)
    }

    /// The builds of one line, newest first. A line with no image yet still has builds.
    public func imageBuilds(in line: ImageLine) throws -> [ImageBuild] {
        try ImageBuild.fetchAll(
            self,
            sql: """
                SELECT * FROM image_builds
                WHERE kind = ? AND projectId IS ? AND agentId IS ? AND baseDefinition IS ?
                ORDER BY COALESCE(startedAt, 0) DESC, id DESC
                """,
            arguments: [line.kind.rawValue, line.projectId, line.agentId, line.baseDefinition])
    }
}
