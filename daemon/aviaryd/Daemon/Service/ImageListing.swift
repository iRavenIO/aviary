import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// What `listImages` reports: one `ImageSummary` per line of images (S9 of the M6 plan).
///
/// A line is one base image and agent, or one project and agent. The row shows the current
/// version, and the status the status table of spec 8.6 gives (`ImageStatusReport`).
enum ImageListing {
    /// One line of images: its versions and its builds.
    private struct Key: Hashable {
        var kind: ImageKind
        var projectId: String?
        var agentId: String?
        var baseDefinition: String?
    }

    /// Reads the images, builds and VMs of the database and builds the rows.
    ///
    /// - Parameters:
    ///   - bases: what the daemon would build now for each base line (ruling K2). A base row
    ///     gets its `baseState` from it, and a line in it with no row is listed as missing.
    ///   - hasDisk: whether a version's disk is in place; a version without one is not usable.
    static func read(
        _ database: AviaryDatabase, maxAgeDays: Int, now: EpochMicroseconds,
        bases: [BaseExpectation] = [], hasDisk: @escaping (Image) -> Bool = { _ in true }
    ) async throws(AviaryError) -> [ImageSummary] {
        do {
            let (images, builds, vms) = try await database.read { db in
                (try Image.fetchAll(db), try ImageBuild.fetchAll(db), try VM.fetchAll(db))
            }
            return summaries(
                images: images, builds: builds, vms: vms, maxAgeDays: maxAgeDays, now: now,
                bases: bases, hasDisk: hasDisk)
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "The images could not be read: \(error)")
        }
    }

    /// The rows, base images first, then project images, each by project and agent.
    ///
    /// Spec is silent on the image key to compare with: the key of the current configuration
    /// needs the project's configuration and the guest binary, which a list does not load. The
    /// current version's own key is used, so Outdated here means "past `images.maxAgeDays`";
    /// the CLI does the same when it cannot compute the key.
    // Spec is silent: In use. The spec has it as a count beside the status (8.6). The row shows
    // it as the status when the image is Ready and a VM runs from it.
    static func summaries(
        images: [Image], builds: [ImageBuild], vms: [VM], maxAgeDays: Int, now: EpochMicroseconds,
        bases: [BaseExpectation] = [], hasDisk: (Image) -> Bool = { _ in true }
    ) -> [ImageSummary] {
        var versions: [Key: [Image]] = [:]
        var lineBuilds: [Key: [ImageBuild]] = [:]
        for image in images {
            let key = Key(
                kind: image.kind, projectId: image.projectId, agentId: image.agentId,
                baseDefinition: image.baseDefinition)
            versions[key, default: []].append(image)
        }
        for build in builds {
            let key = Key(
                kind: build.kind, projectId: build.projectId, agentId: build.agentId,
                baseDefinition: build.baseDefinition)
            lineBuilds[key, default: []].append(build)
        }
        var expected: [Key: BaseExpectation] = [:]
        for base in bases {
            let key = Key(
                kind: .base, projectId: nil, agentId: base.agentId,
                baseDefinition: base.baseDefinition)
            expected[key] = base
        }
        let keys = Set(versions.keys).union(lineBuilds.keys).union(expected.keys)
        let rows: [(Key, ImageSummary)] = keys.compactMap { key in
            let own = versions[key] ?? []
            let ownBuilds = lineBuilds[key] ?? []
            let live = own.filter { $0.state != .deleting }
            let baseState = expected[key].map {
                BaseImageCheck.state(
                    versions: own, builds: ownBuilds, expected: $0, hasDisk: hasDisk)
            }
            // A line whose versions are all being deleted and that has no build is gone, unless
            // it is a base the daemon would build: that one is listed as missing (ruling K2).
            if live.isEmpty && ownBuilds.isEmpty {
                guard let baseState else { return nil }
                return (
                    key,
                    ImageSummary(
                        kind: .base, agentId: key.agentId ?? "", version: 0, status: .missing,
                        baseState: baseState)
                )
            }
            let report = ImageStatusReport.evaluate(
                versions: own, builds: ownBuilds, currentKey: report(key: own),
                maxAgeDays: maxAgeDays, now: now, vms: vms)
            let shown = report.current ?? live.max { $0.version < $1.version }
            var status = Self.state(report.status)
            if status == .ready && report.inUse > 0 { status = .inUse }
            return (
                key,
                ImageSummary(
                    kind: key.kind,
                    // Spec is silent: an image row with no agent shows an empty agent id.
                    agentId: key.agentId ?? "", projectId: key.projectId,
                    version: shown?.version ?? 0, status: status, digest: shown?.digest,
                    sizeBytes: shown?.sizeBytes, builtAt: shown?.builtAt, baseState: baseState)
            )
        }
        return rows.sorted { left, right in
            let (a, b) = (left.0, right.0)
            if a.kind != b.kind { return a.kind == .base }
            if (a.projectId ?? "") != (b.projectId ?? "") {
                return (a.projectId ?? "") < (b.projectId ?? "")
            }
            return (a.agentId ?? "") < (b.agentId ?? "")
        }.map(\.1)
    }

    private static func report(key versions: [Image]) -> String {
        versions.first { $0.current && $0.state != .deleting }?.imageKey ?? ""
    }

    private static func state(_ status: ImageStatus) -> ImageDisplayState {
        switch status {
        case .ready: .ready
        case .building: .building
        case .buildFailed: .buildFailed
        case .outdated: .outdated
        case .missing: .missing
        }
    }
}
