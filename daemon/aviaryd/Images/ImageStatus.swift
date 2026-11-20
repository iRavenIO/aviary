import AviaryKit
import AviaryVM
import Foundation

/// The status of one project's image for one agent (spec 8.6): exactly one of these five.
///
/// "In use" is not a status but a count beside it (`ImageStatusReport.inUse`).
public enum ImageStatus: String, Sendable, Equatable, CaseIterable {
    case ready
    case building
    case buildFailed
    case outdated
    case missing

    /// The word the spec, the CLI and the screens show.
    public var label: String {
        switch self {
        case .ready: "Ready"
        case .building: "Building"
        case .buildFailed: "Build failed"
        case .outdated: "Outdated"
        case .missing: "Missing"
        }
    }
}

/// Why a version no longer serves as Ready (spec 8.5).
public enum OutdatedReason: String, Sendable, Equatable, CaseIterable {
    /// The version's image key differs from the key of the current configuration.
    case keyChanged
    /// The version is older than `images.maxAgeDays`.
    case pastAge
}

/// The warning a run shows when it boots from a version that is not Ready (spec 8.6, Runs).
public enum ImageRunWarning: String, Sendable, Equatable, CaseIterable {
    case building
    case buildFailed
    case outdated

    public var message: String {
        switch self {
        case .building:
            "A new image version is building. This run uses the previous version."
        case .buildFailed:
            "The last image build failed. This run uses the previous version."
        case .outdated:
            "The image is outdated. This run uses it until a new version is built."
        }
    }
}

/// What a run does with the image, by the Runs column of the 8.6 status table.
public enum ImageRunAction: Sendable, Equatable {
    /// Boot from version `imageID`, with a warning or none.
    case use(imageID: String, warning: ImageRunWarning?)
    /// Wait for the build that is running; no version exists yet (Building, none).
    case waitForBuild
    /// Start the first build and wait for it (Missing).
    case startBuildAndWait
    /// Fail the run: the last build failed and no version exists (Build failed, none).
    case fail(message: String)
}

/// The image settings of spec 5.16 that status and retention read.
public struct ImageSettings: Sendable, Equatable {
    /// `images.autoRebuild`, default on (Q14 keeps it on and ungated).
    public var autoRebuild: Bool
    /// `images.maxAgeDays`, default 14.
    public var maxAgeDays: Int
    /// `images.keepVersions`, default 2.
    public var keepVersions: Int

    public static let defaultAutoRebuild = true
    public static let defaultMaxAgeDays = 14
    public static let defaultKeepVersions = 2

    public init(
        autoRebuild: Bool = defaultAutoRebuild, maxAgeDays: Int = defaultMaxAgeDays,
        keepVersions: Int = defaultKeepVersions
    ) {
        self.autoRebuild = autoRebuild
        self.maxAgeDays = maxAgeDays
        self.keepVersions = keepVersions
    }

    /// The `images` section, with the spec 5.16 default for a key it leaves out. The
    /// effective configuration normally carries every default already.
    public init(_ images: ConfigGlobal.Images?) {
        self.init(
            autoRebuild: images?.autoRebuild ?? Self.defaultAutoRebuild,
            maxAgeDays: images?.maxAgeDays ?? Self.defaultMaxAgeDays,
            keepVersions: images?.keepVersions ?? Self.defaultKeepVersions)
    }
}

/// Which VMs use which image versions (spec 8.6, In use; 13.12, base images).
public enum ImageUse {
    /// A VM uses the image it booted from until it has stopped.
    // Spec is silent on a VM that is stopping: its clone still exists, so it counts as in use.
    public static func isActive(_ vm: VM) -> Bool { vm.state != .stopped }

    /// The run and warm VMs booted from any of `imageIDs` that have not stopped: the In use
    /// count of spec 8.6.
    public static func inUseCount(of imageIDs: Set<String>, vms: [VM]) -> Int {
        vms.filter { vm in
            guard isActive(vm), vm.kind == .run || vm.kind == .warm,
                let id = vm.imageId?.rawValue
            else { return false }
            return imageIDs.contains(id)
        }.count
    }

    /// The image ids that some VM which has not stopped booted from, of any VM kind.
    public static func versionsInUse(vms: [VM]) -> Set<String> {
        Set(vms.filter(isActive).compactMap { $0.imageId?.rawValue })
    }
}

/// The status of one image (one project and agent, or one base definition and agent) with
/// the In use count and what a run does.
public struct ImageStatusReport: Sendable, Equatable {
    public var status: ImageStatus
    /// The current version, the one a run boots from. Nil when none exists.
    public var current: Image?
    /// Why the current version is not Ready. Empty when it matches and is young enough, or
    /// when there is none. Filled in every status, so Building and Build failed can say it too.
    public var outdatedReasons: Set<OutdatedReason>
    /// The build that is queued or running, if any.
    public var activeBuild: ImageBuild?
    /// The last build that ended, if any. For Build failed it holds `failedStep`.
    public var lastEndedBuild: ImageBuild?
    /// The run and warm VMs booted from any version of this image.
    public var inUse: Int
    /// What a run does now (spec 8.6, Runs).
    public var run: ImageRunAction
}

extension ImageStatusReport {
    /// The status table of spec 8.6, as a pure function.
    ///
    /// - Parameters:
    ///   - versions: every `images` row of this one image (one project and agent, or one base
    ///     definition and agent). Rows of other images must not be passed.
    ///   - builds: every `image_builds` row of the same image.
    ///   - currentKey: the image key of the current configuration (`ImageKey.compute`).
    ///   - maxAgeDays: `images.maxAgeDays`.
    ///   - now: the current time.
    ///   - vms: the VM rows; only run and warm VMs that have not stopped count.
    public static func evaluate(
        versions: [Image], builds: [ImageBuild], currentKey: String, maxAgeDays: Int,
        now: EpochMicroseconds, vms: [VM]
    ) -> ImageStatusReport {
        let current = versions.first { $0.current && $0.state != .deleting }
        let reasons =
            current.map {
                outdatedReasons(of: $0, currentKey: currentKey, maxAgeDays: maxAgeDays, now: now)
            } ?? []
        // Spec is silent on a queued build: one waits for a free slot (one build at a time),
        // so it counts as Building like a running one.
        let activeBuild = builds.filter { $0.state == .queued || $0.state == .running }
            .max(by: buildOrder)
        let lastEnded = builds.filter { !($0.state == .queued || $0.state == .running) }
            .max(by: buildOrder)
        let inUse = ImageUse.inUseCount(of: Set(versions.map(\.id)), vms: vms)

        let status: ImageStatus
        let run: ImageRunAction
        if activeBuild != nil {
            status = .building
            run = current.map { .use(imageID: $0.id, warning: .building) } ?? .waitForBuild
        } else if let lastEnded, failedForCurrentKey(lastEnded, currentKey: currentKey) {
            status = .buildFailed
            run =
                current.map { .use(imageID: $0.id, warning: .buildFailed) }
                ?? .fail(message: failureMessage(lastEnded))
        } else if let current {
            if reasons.isEmpty {
                status = .ready
                run = .use(imageID: current.id, warning: nil)
            } else {
                status = .outdated
                run = .use(imageID: current.id, warning: .outdated)
            }
        } else if let lastEnded, refusedForSpace(lastEnded, currentKey: currentKey) {
            // ADR 0007: a build refused for free space is a capacity refusal, not a failed
            // build. Nothing was built, so the image is Missing, and the run is told what to
            // delete rather than to fix the image section.
            status = .missing
            run = .fail(message: spaceRefusalMessage(lastEnded))
        } else {
            // A build that failed for an older key leaves nothing that applies now, so a new
            // build starts (8.6: "Wait for the build that starts now").
            status = .missing
            run = .startBuildAndWait
        }
        return ImageStatusReport(
            status: status, current: current, outdatedReasons: reasons, activeBuild: activeBuild,
            lastEndedBuild: lastEnded, inUse: inUse, run: run)
    }

    /// Why `version` is Outdated (spec 8.5): its key differs, or it is older than
    /// `maxAgeDays`.
    public static func outdatedReasons(
        of version: Image, currentKey: String, maxAgeDays: Int, now: EpochMicroseconds
    ) -> Set<OutdatedReason> {
        var reasons: Set<OutdatedReason> = []
        if version.imageKey != currentKey { reasons.insert(.keyChanged) }
        if isPastAge(version, maxAgeDays: maxAgeDays, now: now) { reasons.insert(.pastAge) }
        return reasons
    }

    /// One day in microseconds.
    public static let microsecondsPerDay: EpochMicroseconds = 86_400 * 1_000_000

    /// True when `version` is older than `maxAgeDays` (spec 8.5: "older than").
    // Spec is silent on a version with no builtAt: its age is unknown, so it is not aged out.
    public static func isPastAge(_ version: Image, maxAgeDays: Int, now: EpochMicroseconds)
        -> Bool
    {
        guard let builtAt = version.builtAt else { return false }
        let (limit, overflow) = EpochMicroseconds(max(0, maxAgeDays))
            .multipliedReportingOverflow(by: microsecondsPerDay)
        if overflow { return false }
        return now - builtAt > limit
    }

    /// True when `build` ended without a version and was building for `currentKey`.
    // Spec is silent on which ended builds make the status Build failed. A failed, cancelled or
    // interrupted build counts (8.4 treats the three alike). It counts only while it was for the
    // current key: once the configuration, the base or the guest moved on, that failure no
    // longer describes the image, which is then Outdated or Missing (GI-12 ends with Build
    // failed followed by Outdated after a base update). A build with no recorded key counts.
    // A build refused at its turn for free space (ADR 0007) is not a failure of the image and
    // never counts.
    static func failedForCurrentKey(_ build: ImageBuild, currentKey: String) -> Bool {
        guard build.state == .failed || build.state == .cancelled || build.state == .interrupted
        else { return false }
        guard build.failedStep != BuildDriver.freeSpaceStep else { return false }
        guard let key = build.imageKey else { return true }
        return key == currentKey
    }

    /// True when `build` was refused at its turn because the volume had too little free space
    /// (`BuildDriver.freeSpaceStep`), for `currentKey`.
    static func refusedForSpace(_ build: ImageBuild, currentKey: String) -> Bool {
        guard build.state == .failed, build.failedStep == BuildDriver.freeSpaceStep else {
            return false
        }
        guard let key = build.imageKey else { return true }
        return key == currentKey
    }

    /// The run's message after a space refusal, with what can be deleted (ADR 0007).
    // Spec is silent on when the build starts again. As after Build failed, no build starts on
    // its own (spec 8.4: no automatic retry); the message says how to start it.
    static func spaceRefusalMessage(_ build: ImageBuild) -> String {
        "The image build \(build.id) did not start: the disk had too little free space, and no "
            + "earlier version exists. \(FreeSpace.whatToDelete) Then run: aviary image build"
    }

    static func failureMessage(_ build: ImageBuild) -> String {
        let step = build.failedStep.map { " at step \"\($0)\"" } ?? ""
        return "The image build \(build.id) failed\(step) and no earlier version exists."
            + " Fix the image section, then run: aviary image build"
    }

    /// Orders builds by when they ended or started, then by id (build ids are time-ordered).
    static func buildOrder(_ lhs: ImageBuild, _ rhs: ImageBuild) -> Bool {
        let left = lhs.endedAt ?? lhs.startedAt ?? 0
        let right = rhs.endedAt ?? rhs.startedAt ?? 0
        if left != right { return left < right }
        return lhs.id < rhs.id
    }
}

/// The v1 reading of `images.autoRebuild` (question Q14), for the run path of M2.
///
/// The file watcher is not in v1, so nothing rebuilds on a file change. Instead:
/// - With the key on, an image whose key no longer matches, or that is past
///   `images.maxAgeDays`, is rebuilt when it is next used.
/// - With the key off, it is only marked Outdated; a build starts only by `aviary image build`.
/// - A Missing image is built at its first use whatever the key says (8.6, Missing), unless
///   its last build was refused for free space: then the person frees space and builds.
/// - Building starts nothing more; Build failed starts nothing either, because there is no
///   automatic retry (8.4).
public enum AutoRebuild {
    /// The trigger of the build to start when the image is next used, or nil for none.
    ///
    /// `currentBaseImageID` is the id of the base version the next build would clone. When it
    /// differs from the base of the current version, the trigger is `base`.
    // Spec is silent on how to tell a configuration change from a guest update: the key hides
    // which input changed. A key change with the same base is recorded as `config`.
    public static func triggerAtNextUse(
        _ report: ImageStatusReport, autoRebuild: Bool, currentBaseImageID: String? = nil
    ) -> BuildTrigger? {
        switch report.status {
        case .missing:
            // A Missing image after a space refusal waits for the person (ADR 0007).
            if case .fail = report.run { return nil }
            return .config
        case .ready, .building, .buildFailed:
            return nil
        case .outdated:
            guard autoRebuild else { return nil }
            if report.outdatedReasons.contains(.keyChanged) {
                if let currentBaseImageID, let base = report.current?.baseImageId,
                    base != currentBaseImageID
                {
                    return .base
                }
                return .config
            }
            return report.outdatedReasons.contains(.pastAge) ? .age : nil
        }
    }
}
