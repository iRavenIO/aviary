import Foundation

/// The state of an image as a screen shows it (spec 5.13 and 8.6): one of the five statuses of
/// 8.6, or In use.
///
/// Spec is silent: the name. `ImageState` already names the stored state of an `images` row
/// (`ready`, `superseded`, `deleting`), so this one is `ImageDisplayState`.
public enum ImageDisplayState: String, Sendable, Codable, CaseIterable {
    case ready
    case building
    case outdated
    case buildFailed
    case missing
    case inUse
}

/// The state of a base image against the definition the daemon would build now (ruling K2 of
/// the wave 11 plan of M5).
public enum BaseImageState: String, Sendable, Codable, CaseIterable {
    /// No usable version exists.
    case missing
    /// The current version was built from the current definition, guest binary and agent
    /// version.
    case current
    /// The current version's recorded key differs from the key of the current definition,
    /// guest binary and agent version. A run may still use it.
    case outOfDate
    /// A build of the base is queued or running.
    case building
}

/// One line of images, as `listImages` reports it (S9 of the M6 plan): the current version of a
/// base image or of a project's image for one agent.
public struct ImageSummary: Codable, Sendable, Equatable {
    public var kind: ImageKind
    public var agentId: String
    public var projectId: String?
    /// The version number. 0 when the line has no version yet (a build is running or failed).
    public var version: Int
    public var status: ImageDisplayState
    public var digest: String?
    public var sizeBytes: Int64?
    public var builtAt: EpochMicroseconds?
    /// For a base image only: missing, current, out of date or building (ruling K2, protocol
    /// 15). Nil for a project image, and for a base the daemon cannot judge.
    public var baseState: BaseImageState?

    public init(
        kind: ImageKind, agentId: String, projectId: String? = nil, version: Int,
        status: ImageDisplayState, digest: String? = nil, sizeBytes: Int64? = nil,
        builtAt: EpochMicroseconds? = nil, baseState: BaseImageState? = nil
    ) {
        self.kind = kind
        self.agentId = agentId
        self.projectId = projectId
        self.version = version
        self.status = status
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.builtAt = builtAt
        self.baseState = baseState
    }
}

// MARK: Image builds through the daemon (spec 14.1, M2b ruling T14)

/// The request of `imageStatus` and of `buildImage`: one project's image for one agent.
///
/// Spec 14.1 names the project by its id. Ruling T14 bounds "the project path": the client sends
/// the project's root folder, as in `StartRunRequest`, and the daemon finds the project's id.
public struct ImageRequest: Codable, Sendable, Equatable {
    /// The absolute path of the project's root folder.
    public var projectRoot: String
    public var agentId: String

    public init(projectRoot: String, agentId: String) {
        self.projectRoot = projectRoot
        self.agentId = agentId
    }
}

/// The request of `buildBase(baseDefinition, agentId)` (spec 14.1).
public struct BuildBaseRequest: Codable, Sendable, Equatable {
    public var agentId: String
    /// The base definition. Nil means the one base of this version.
    // Spec is silent: whether the client must name the base. v1 has one, so it may leave it out.
    public var baseDefinition: String?

    public init(agentId: String, baseDefinition: String? = nil) {
        self.agentId = agentId
        self.baseDefinition = baseDefinition
    }
}

/// One build, as `listBuilds`, `buildImage`, `buildBase` and `cancelBuild` report it: the row
/// of `image_builds` (spec 13.10) without its storage fields.
public struct BuildSummary: Codable, Sendable, Equatable {
    /// The build id, of the form `build_<ULID>`.
    public var id: String
    public var kind: ImageKind
    public var projectId: String?
    public var agentId: String?
    public var baseDefinition: String?
    public var trigger: BuildTrigger
    public var state: BuildState
    public var startedAt: EpochMicroseconds?
    public var endedAt: EpochMicroseconds?
    public var failedStep: String?
    /// The image the build made, once it succeeded.
    public var imageId: String?
    /// Set only in the reply of `cancelBuild`: true when a run waits for the build, so the
    /// cancel did not stop it and the build goes on for the run (ruling T16, C-1).
    // Spec is silent: how the reply says so. An optional field keeps the change additive.
    public var keptForRun: Bool?

    public init(
        id: String, kind: ImageKind, projectId: String? = nil, agentId: String? = nil,
        baseDefinition: String? = nil, trigger: BuildTrigger, state: BuildState,
        startedAt: EpochMicroseconds? = nil, endedAt: EpochMicroseconds? = nil,
        failedStep: String? = nil, imageId: String? = nil, keptForRun: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.projectId = projectId
        self.agentId = agentId
        self.baseDefinition = baseDefinition
        self.trigger = trigger
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.failedStep = failedStep
        self.imageId = imageId
        self.keptForRun = keptForRun
    }

    /// Whether the build has ended: it is neither queued nor running.
    public var hasEnded: Bool { state != .queued && state != .running }
}

/// The reply of `buildImage` and `buildBase`. A request for a build that is already queued or
/// running joins it (ruling T14): `joined` is then true and `build` is that build. When nothing
/// is to build (spec 8.4 step 1), `build` is nil and `nothingBuilt` says why (ruling T16).
public struct BuildStartReply: Codable, Sendable, Equatable {
    public var build: BuildSummary?
    public var joined: Bool
    /// Why no build started, one or two sentences. Nil when `build` is set.
    public var nothingBuilt: String?

    public init(build: BuildSummary, joined: Bool) {
        self.build = build
        self.joined = joined
        self.nothingBuilt = nil
    }

    /// The reply when nothing is to build.
    public init(nothingBuilt: String) {
        self.build = nil
        self.joined = false
        self.nothingBuilt = nothingBuilt
    }
}

/// The reply of `imageStatus(projectId, agentId)` (spec 14.1 and 8.6). The daemon words the
/// reasons and the run action, so every client shows the same text.
// Spec is silent: the shape of the reply. It holds what `aviary image status` prints.
public struct ImageStatusReply: Codable, Sendable, Equatable {
    public var projectId: String
    public var agentId: String
    /// One of the five statuses of 8.6. `inUse` is not used here: `inUse` below counts the VMs.
    public var status: ImageDisplayState
    /// The current version, when there is one.
    public var current: ImageSummary?
    /// The id of the current version, such as `img_<ULID>`.
    public var currentImageId: String?
    /// How many VMs use a version of this image.
    public var inUse: Int
    /// Why the image is Outdated, one sentence each. Empty when it is not.
    public var outdatedReasons: [String]
    /// The build that is queued or running.
    public var activeBuild: BuildSummary?
    /// The last build that ended.
    public var lastEndedBuild: BuildSummary?
    /// What a run of this project would do with the image now, as a sentence.
    public var runAction: String

    public init(
        projectId: String, agentId: String, status: ImageDisplayState,
        current: ImageSummary? = nil, currentImageId: String? = nil, inUse: Int = 0,
        outdatedReasons: [String] = [], activeBuild: BuildSummary? = nil,
        lastEndedBuild: BuildSummary? = nil, runAction: String
    ) {
        self.projectId = projectId
        self.agentId = agentId
        self.status = status
        self.current = current
        self.currentImageId = currentImageId
        self.inUse = inUse
        self.outdatedReasons = outdatedReasons
        self.activeBuild = activeBuild
        self.lastEndedBuild = lastEndedBuild
        self.runAction = runAction
    }
}

/// The filter of `listBuilds(filter)` (spec 14.1). Nil fields match every build.
// Spec is silent: the fields of the filter. These are what `aviary image logs` needs to find
// the latest build of a project's image, plus a page as in `RunListRequest`.
public struct BuildListRequest: Codable, Sendable, Equatable {
    /// The absolute path of a project's root folder: only the builds of its image.
    public var projectRoot: String?
    public var agentId: String?
    public var kind: ImageKind?
    /// Only the builds that are queued or running.
    public var activeOnly: Bool
    public var limit: Int
    public var offset: Int

    public init(
        projectRoot: String? = nil, agentId: String? = nil, kind: ImageKind? = nil,
        activeOnly: Bool = false, limit: Int = 50, offset: Int = 0
    ) {
        self.projectRoot = projectRoot
        self.agentId = agentId
        self.kind = kind
        self.activeOnly = activeOnly
        self.limit = limit
        self.offset = offset
    }
}

/// One piece of a build's log, the reply of `readBuildLog(buildId, offset)` (amendment C7).
public struct BuildLogChunk: Codable, Sendable, Equatable {
    /// The most one call returns (amendment C7).
    public static let maxBytes = 64 << 10

    public var buildId: String
    /// The bytes of the log from the offset asked for, at most `maxBytes`. They are not
    /// sanitised: a client passes them through `SafeText` before a terminal shows them.
    public var bytes: Data
    /// The offset to ask for next.
    public var nextOffset: Int
    /// Whether the build has ended and this piece reaches the end of its log: nothing more will
    /// come. While it is false, the client asks again from `nextOffset`.
    public var ended: Bool

    public init(buildId: String, bytes: Data, nextOffset: Int, ended: Bool) {
        self.buildId = buildId
        self.bytes = bytes
        self.nextOffset = nextOffset
        self.ended = ended
    }
}

/// The reply of `listImages` from protocol 16 (ruling L8): the lines of images and the value of
/// `images.autoRebuild` of the Global configuration, so the app starts a base build by itself
/// only when it is true.
public struct ImageListReply: Codable, Sendable, Equatable {
    public var images: [ImageSummary]
    /// `images.autoRebuild` of the Global configuration; its default is true.
    public var autoRebuild: Bool

    public init(images: [ImageSummary], autoRebuild: Bool) {
        self.images = images
        self.autoRebuild = autoRebuild
    }
}
