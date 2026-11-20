import AviaryKit
import Foundation

/// The retention rules of spec 8.6 and 13.12 for image versions, base images and build logs,
/// as pure functions. The caller deletes what a plan names; nothing here touches a file.
///
/// Version pins by a run override are not in v1 (ADR 0006, Images row), so "pinned" never
/// keeps a version here.
public enum Retention {
    /// What to keep and what to delete, as image ids in ascending order.
    public struct Plan: Sendable, Equatable {
        public var keep: [String]
        public var delete: [String]

        public init(keep: [String], delete: [String]) {
            self.keep = keep
            self.delete = delete
        }

        public static let nothing = Plan(keep: [], delete: [])
    }

    /// How long the log of a failed build is kept (spec 13.12).
    public static let failedBuildLogDays = 30

    /// The versions of one project's image for one agent to keep and to delete (spec 8.6).
    ///
    /// Kept: the current version, the `keepVersions - 1` newest other Ready versions, and every
    /// version in use. Every other version is deleted.
    ///
    /// - Parameters:
    ///   - versions: every `images` row of this one image.
    ///   - inUse: the ids of versions some VM still runs from (`ImageUse.versionsInUse`).
    ///   - keepVersions: `images.keepVersions`; a value below 1 counts as 1, so the current
    ///     version is always kept.
    // Spec is silent on what "previous" means when the current version is not the newest (8.4
    // step 1 can make an older Ready version current again). The newest other versions by
    // version number are kept. "Ready" covers the `ready` and `superseded` states: both are
    // complete versions; `deleting` ones are already on their way out.
    public static func goldenVersions(_ versions: [Image], inUse: Set<String>, keepVersions: Int)
        -> Plan
    {
        var keep: Set<String> = []
        if let current = versions.first(where: { $0.current && $0.state != .deleting }) {
            keep.insert(current.id)
        }
        let previous = versions.filter { !keep.contains($0.id) && $0.state != .deleting }
            .sorted { $0.version > $1.version }
            .prefix(max(1, keepVersions) - 1)
        keep.formUnion(previous.map(\.id))
        keep.formUnion(versions.map(\.id).filter(inUse.contains))
        let delete = versions.map(\.id).filter { !keep.contains($0) }
        return Plan(keep: keep.sorted(), delete: delete.sorted())
    }

    /// Retention after `build` ended. A build that did not succeed never deletes or replaces a
    /// version (spec 8.6), so it gives `Plan.nothing`.
    public static func afterBuild(
        _ build: ImageBuild, versions: [Image], inUse: Set<String>, keepVersions: Int
    ) -> Plan {
        guard build.state == .succeeded else { return .nothing }
        return goldenVersions(versions, inUse: inUse, keepVersions: keepVersions)
    }

    /// The base image versions to keep and to delete (spec 13.12): a base is kept until no
    /// current Golden Image or running VM uses it.
    ///
    /// - Parameters:
    ///   - bases: the `images` rows of kind `base`.
    ///   - images: the `images` rows of kind `project`.
    ///   - vms: the VM rows; a VM of any kind that has not stopped keeps the image it booted
    ///     from, so a build VM keeps the base it cloned.
    // Spec is silent on the current base version itself: it is kept even when no Golden Image
    // uses it yet, because the next build and every run without an image section use it.
    public static func baseImages(_ bases: [Image], images: [Image], vms: [VM]) -> Plan {
        let usedByCurrent = Set(
            images.filter { $0.current && $0.state != .deleting }.compactMap(\.baseImageId))
        let usedByVM = ImageUse.versionsInUse(vms: vms)
        var keep: [String] = []
        var delete: [String] = []
        for base in bases {
            let isCurrent = base.current && base.state != .deleting
            if isCurrent || usedByCurrent.contains(base.id) || usedByVM.contains(base.id) {
                keep.append(base.id)
            } else {
                delete.append(base.id)
            }
        }
        return Plan(keep: keep.sorted(), delete: delete.sorted())
    }

    /// The builds whose log blob can be released (spec 13.12): a log stays with its image
    /// version, and the log of a build that ended without a version stays 30 days.
    ///
    /// - Parameters:
    ///   - builds: the `image_builds` rows.
    ///   - deletedImageIDs: the versions deleted, or being deleted, by retention.
    ///   - now: the current time.
    /// - Returns: build ids in ascending order.
    // Spec is silent on a cancelled or interrupted build's log: it is kept like a failed one.
    // An ended build with no time recorded is kept, because its age is unknown. A succeeded
    // build that made no version keeps its log.
    public static func buildLogsToRelease(
        _ builds: [ImageBuild], deletedImageIDs: Set<String>, now: EpochMicroseconds
    ) -> [String] {
        let limit = EpochMicroseconds(failedBuildLogDays) * ImageStatusReport.microsecondsPerDay
        var release: [String] = []
        for build in builds where build.logBlob != nil {
            switch build.state {
            case .queued, .running:
                continue
            case .succeeded:
                if let imageID = build.imageId, deletedImageIDs.contains(imageID) {
                    release.append(build.id)
                }
            case .failed, .cancelled, .interrupted:
                if let ended = build.endedAt ?? build.startedAt, now - ended > limit {
                    release.append(build.id)
                }
            }
        }
        return release.sorted()
    }
}
