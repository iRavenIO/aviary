import Foundation

// Golden images (code name custom images) over XPC: premium plan E, section 1.14. Protocol 26.
//
// Every request checks its fields when it is made by a throwing initialiser and again when it
// is decoded, so the daemon gets no request that breaks a rule of 1.6, 1.7 or 1.14 out of a
// decode. The daemon checks again what only it can know: that the agent is known, that the
// project is registered, and the path rule of 1.7 steps 2 to 4.

// MARK: Tag

/// A golden image tag (section 1.6): `^[a-z0-9][a-z0-9._-]{0,31}$` and no `..`. ASCII only, so
/// 1 to 32 bytes; no `/`, no space, no NUL, no upper case. This is the one tag rule: the
/// daemon's store uses it too.
public struct CustomImageTag: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    /// The longest tag, in bytes.
    public static let maxBytes = 32

    /// The refusal of a tag the rule refuses. It does not repeat the tag.
    public static let ruleMessage =
        "A golden image tag must be 1 to 32 characters of a to z, 0 to 9, '.', '_' or '-', "
        + "start with a letter or digit, and hold no '..'."

    public let rawValue: String

    /// Nil for a tag the rule refuses.
    public init?(_ text: String) {
        guard Self.isValid(text) else { return nil }
        rawValue = text
    }

    /// Throws `.configInvalid` with `ruleMessage` for a tag the rule refuses.
    public static func parse(_ text: String) throws(AviaryError) -> CustomImageTag {
        guard let tag = CustomImageTag(text) else {
            throw AviaryError(.configInvalid, message: ruleMessage)
        }
        return tag
    }

    /// True when `tag` follows the rule of section 1.6.
    public static func isValid(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        guard (1...maxBytes).contains(bytes.count) else { return false }
        func lowerOrDigit(_ byte: UInt8) -> Bool {
            (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
        }
        guard lowerOrDigit(bytes[0]) else { return false }
        var previousDot = false
        for byte in bytes.dropFirst() {
            guard lowerOrDigit(byte) || byte == 0x2E || byte == 0x5F || byte == 0x2D else {
                return false
            }
            if byte == 0x2E && previousDot { return false }
            previousDot = byte == 0x2E
        }
        return true
    }

    public var description: String { rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try Self.parse(decoder.singleValueContainer().decode(String.self)).rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: Choice

/// Which golden image a run of a project and agent uses: `newest`, `none` or `tag:<tag>`.
public enum CustomImageChoice: Sendable, Hashable, Codable {
    case newest
    case none
    case tag(CustomImageTag)

    /// Nil for anything else, also for `tag:` with a tag that 1.6 refuses.
    public init?(rawValue: String) {
        switch rawValue {
        case "newest": self = .newest
        case "none": self = .none
        default:
            guard rawValue.hasPrefix("tag:"),
                let tag = CustomImageTag(String(rawValue.dropFirst(4)))
            else { return nil }
            self = .tag(tag)
        }
    }

    public var rawValue: String {
        switch self {
        case .newest: "newest"
        case .none: "none"
        case .tag(let tag): "tag:\(tag.rawValue)"
        }
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let choice = CustomImageChoice(rawValue: text) else {
            throw AviaryError(
                .invalidState, message: "The choice must be newest, none or tag:<tag>.")
        }
        self = choice
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: Shared rules

/// The rules of the fields of the golden image calls that the client can check.
public enum CustomImageLimits {
    /// The longest project root, in bytes (section 1.7).
    public static let projectRootBytes = 1024
    /// The longest agent id, in bytes. Spec is silent: 64, as a short config key.
    public static let agentIdBytes = 64
    /// The most found files in a status or a create answer (the guest's limit).
    public static let foundFiles = GuestLimits.sessionFoundFiles
    /// The longest found file path.
    public static let foundFileBytes = GuestLimits.sessionFoundFileBytes

    /// The refusal of a project root (section 1.7, step 1).
    public static let projectRootMessage =
        "The project folder must be an absolute path of at most 1024 bytes."
    /// The refusal of an agent id.
    public static let agentIdMessage = "The agent id is not valid."

    /// Throws unless `root` is absolute, at most `projectRootBytes` and holds no NUL. The
    /// daemon also refuses a symlink and an unregistered folder.
    public static func checkProjectRoot(_ root: String) throws(AviaryError) {
        guard root.hasPrefix("/"), root.utf8.count <= projectRootBytes,
            !root.utf8.contains(0)
        else {
            throw AviaryError(.invalidState, message: projectRootMessage)
        }
    }

    /// Throws unless `agentId` has the form of an agent id: a lowercase letter, then lowercase
    /// letters, digits and `-`, at most `agentIdBytes`. Spec is silent: the form; the daemon
    /// also refuses an agent it does not know.
    public static func checkAgentId(_ agentId: String) throws(AviaryError) {
        let bytes = Array(agentId.utf8)
        guard let first = bytes.first, (0x61...0x7A).contains(first),
            bytes.count <= agentIdBytes,
            bytes.allSatisfy({
                (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D
            })
        else {
            throw AviaryError(.invalidState, message: agentIdMessage)
        }
    }

    /// Throws unless `rows` and `columns` are in `ShellLimits.dimension`.
    public static func checkShellSize(rows: Int, columns: Int) throws(AviaryError) {
        guard ShellLimits.dimension.contains(rows), ShellLimits.dimension.contains(columns) else {
            throw AviaryError(.invalidState, message: ShellLimits.sizeMessage)
        }
    }

    /// Throws unless the found files and the privilege fault keep the guest's limits.
    static func checkFound(_ files: [String], fault: String?) throws(AviaryError) {
        guard files.count <= foundFiles,
            files.allSatisfy({
                $0.hasPrefix("/") && $0.utf8.count <= foundFileBytes && !$0.utf8.contains(0)
            }),
            (fault?.utf8.count ?? 0) <= GuestLimits.privilegeFaultBytes
        else {
            throw AviaryError(.invalidState, message: "The found files are not valid.")
        }
    }

    /// Parses an id of the given kind, or throws `.invalidState` naming the kind.
    public static func parse<P: IDPrefix>(
        _ text: String, as _: PrefixedID<P>.Type
    ) throws(AviaryError) -> PrefixedID<P> {
        guard let id = PrefixedID<P>(rawValue: text) else {
            throw AviaryError(.invalidState, message: "Not a \(P.prefix) id.")
        }
        return id
    }
}

// MARK: Calls

/// How an image session starts: from the base (New) or from a golden image (Edit).
public enum ImageSessionMode: String, Sendable, Codable, CaseIterable {
    case new
    case edit
}

/// The state of an image session.
public enum ImageSessionState: String, Sendable, Codable, CaseIterable {
    case starting
    case ready
    case sealing
    case done
    case failed
}

/// One golden image version, a line of `listCustomImages`.
public struct CustomImageSummary: Codable, Sendable, Equatable {
    public var id: CustomImageID
    public var agentId: String
    public var projectId: String
    public var projectPath: String
    public var tag: CustomImageTag?
    /// The version as text, `v0.<minor>.<patch>`.
    public var version: String
    public var sizeBytes: Int64
    public var createdAt: EpochMicroseconds
    /// True while a run or a VM uses the version.
    public var inUse: Bool

    public init(
        id: CustomImageID, agentId: String, projectId: String, projectPath: String,
        tag: CustomImageTag?, version: String, sizeBytes: Int64, createdAt: EpochMicroseconds,
        inUse: Bool
    ) {
        self.id = id
        self.agentId = agentId
        self.projectId = projectId
        self.projectPath = projectPath
        self.tag = tag
        self.version = version
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
        self.inUse = inUse
    }
}

/// The request of `listCustomImages`. Nil fields mean every project or every agent.
public struct ListCustomImagesRequest: Codable, Sendable, Equatable {
    public private(set) var projectRoot: String?
    public private(set) var agentId: String?

    public init(projectRoot: String? = nil, agentId: String? = nil) throws(AviaryError) {
        self.projectRoot = projectRoot
        self.agentId = agentId
        try validate()
    }

    public func validate() throws(AviaryError) {
        if let projectRoot { try CustomImageLimits.checkProjectRoot(projectRoot) }
        if let agentId { try CustomImageLimits.checkAgentId(agentId) }
    }

    private enum CodingKeys: String, CodingKey { case projectRoot, agentId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectRoot = try c.decodeIfPresent(String.self, forKey: .projectRoot)
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
        try validate()
    }
}

/// The request of `startImageSession`.
public struct StartImageSessionRequest: Codable, Sendable, Equatable {
    public private(set) var projectRoot: String
    public private(set) var agentId: String
    public private(set) var mode: ImageSessionMode
    /// The golden image to start from. Required for `edit`, refused for `new`.
    public private(set) var sourceId: CustomImageID?
    /// The tag the new version gets; nil keeps the source's tag (Edit) or none (New).
    public private(set) var tag: CustomImageTag?

    public init(
        projectRoot: String, agentId: String, mode: ImageSessionMode,
        sourceId: CustomImageID? = nil, tag: CustomImageTag? = nil
    ) throws(AviaryError) {
        self.projectRoot = projectRoot
        self.agentId = agentId
        self.mode = mode
        self.sourceId = sourceId
        self.tag = tag
        try validate()
    }

    public func validate() throws(AviaryError) {
        try CustomImageLimits.checkProjectRoot(projectRoot)
        try CustomImageLimits.checkAgentId(agentId)
        // Spec is silent: New with a source. It is refused so one request has one meaning.
        guard (mode == .edit) == (sourceId != nil) else {
            throw AviaryError(
                .invalidState, message: "Edit needs a golden image to start from; New takes none.")
        }
    }

    private enum CodingKeys: String, CodingKey { case projectRoot, agentId, mode, sourceId, tag }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectRoot = try c.decode(String.self, forKey: .projectRoot)
        agentId = try c.decode(String.self, forKey: .agentId)
        mode = try c.decode(ImageSessionMode.self, forKey: .mode)
        sourceId = try c.decodeIfPresent(CustomImageID.self, forKey: .sourceId)
        tag = try c.decodeIfPresent(CustomImageTag.self, forKey: .tag)
        try validate()
    }
}

/// The reply of `startImageSession`.
public struct ImageSessionStarted: Codable, Sendable, Equatable {
    public var sessionId: BuildID
    public var state: ImageSessionState

    public init(sessionId: BuildID, state: ImageSessionState) {
        self.sessionId = sessionId
        self.state = state
    }
}

/// The reply of `imageSessionStatus`.
public struct ImageSessionStatusReply: Codable, Sendable, Equatable {
    public var state: ImageSessionState
    public var message: String?
    /// The credential files the session check found, by path only.
    public var foundFiles: [String]
    public var privilegeFault: String?
    /// Set once the state is `done`.
    public var imageId: CustomImageID?

    public init(
        state: ImageSessionState, message: String? = nil, foundFiles: [String] = [],
        privilegeFault: String? = nil, imageId: CustomImageID? = nil
    ) {
        self.state = state
        self.message = message
        self.foundFiles = foundFiles
        self.privilegeFault = privilegeFault
        self.imageId = imageId
    }

    private enum CodingKeys: String, CodingKey {
        case state, message, foundFiles, privilegeFault, imageId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(ImageSessionState.self, forKey: .state)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        foundFiles = try c.decode([String].self, forKey: .foundFiles)
        privilegeFault = try c.decodeIfPresent(String.self, forKey: .privilegeFault)
        imageId = try c.decodeIfPresent(CustomImageID.self, forKey: .imageId)
        try CustomImageLimits.checkFound(foundFiles, fault: privilegeFault)
    }
}

/// The request of `createCustomImage`: seal the session's disk as a new version.
public struct CreateCustomImageRequest: Codable, Sendable, Equatable {
    public var sessionId: BuildID
    /// The tag of the new version; nil keeps the session's tag.
    public var tag: CustomImageTag?
    /// True only after the person saw the found files and agreed (section 1.12, step 2).
    public var allowFoundFiles: Bool

    public init(sessionId: BuildID, tag: CustomImageTag? = nil, allowFoundFiles: Bool = false) {
        self.sessionId = sessionId
        self.tag = tag
        self.allowFoundFiles = allowFoundFiles
    }
}

/// The reply of `createCustomImage`: the new version, or the found files that stopped it.
public struct CreateCustomImageReply: Codable, Sendable, Equatable {
    public var imageId: CustomImageID?
    /// The version as text, `v0.<minor>.<patch>`.
    public var version: String?
    public var foundFiles: [String]
    public var privilegeFault: String?

    public init(
        imageId: CustomImageID? = nil, version: String? = nil, foundFiles: [String] = [],
        privilegeFault: String? = nil
    ) {
        self.imageId = imageId
        self.version = version
        self.foundFiles = foundFiles
        self.privilegeFault = privilegeFault
    }

    private enum CodingKeys: String, CodingKey { case imageId, version, foundFiles, privilegeFault }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        imageId = try c.decodeIfPresent(CustomImageID.self, forKey: .imageId)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        foundFiles = try c.decode([String].self, forKey: .foundFiles)
        privilegeFault = try c.decodeIfPresent(String.self, forKey: .privilegeFault)
        try CustomImageLimits.checkFound(foundFiles, fault: privilegeFault)
    }
}

/// The request of `renameCustomImageTag`. A nil `newTag` removes the tag of the series.
public struct RenameCustomImageTagRequest: Codable, Sendable, Equatable {
    public var imageId: CustomImageID
    public var newTag: CustomImageTag?

    public init(imageId: CustomImageID, newTag: CustomImageTag?) {
        self.imageId = imageId
        self.newTag = newTag
    }
}

/// The request of `setCustomImageChoice`.
public struct SetCustomImageChoiceRequest: Codable, Sendable, Equatable {
    public private(set) var projectRoot: String
    public private(set) var agentId: String
    public private(set) var choice: CustomImageChoice

    public init(
        projectRoot: String, agentId: String, choice: CustomImageChoice
    ) throws(AviaryError) {
        self.projectRoot = projectRoot
        self.agentId = agentId
        self.choice = choice
        try validate()
    }

    public func validate() throws(AviaryError) {
        try CustomImageLimits.checkProjectRoot(projectRoot)
        try CustomImageLimits.checkAgentId(agentId)
    }

    private enum CodingKeys: String, CodingKey { case projectRoot, agentId, choice }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectRoot = try c.decode(String.self, forKey: .projectRoot)
        agentId = try c.decode(String.self, forKey: .agentId)
        choice = try c.decode(CustomImageChoice.self, forKey: .choice)
        try validate()
    }
}

/// The reply of the golden image calls that answer nothing.
public struct CustomImageDone: Codable, Sendable, Equatable {
    public init() {}
}
