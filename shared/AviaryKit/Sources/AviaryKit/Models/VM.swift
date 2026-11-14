import Foundation

/// Spec 7.2 / 13.10. `macos` is deferred in v1 (M10) but kept in the model.
public enum GuestOS: String, Sendable, Codable, CaseIterable {
    case linux, macos
}

public enum VMKind: String, Sendable, Codable, CaseIterable {
    case run, warm, build
}

/// Spec 5.15 (VM list): Status (Booting, Running, Warm, Stopping, Stopped).
public enum VMState: String, Sendable, Codable, CaseIterable {
    case booting, running, warm, stopping, stopped
}

/// Spec 13.10, table `vms`.
public struct VM: Sendable, Equatable, Codable {
    public var id: VMID
    public var kind: VMKind
    public var imageId: AnyImageID?
    public var guest: GuestOS
    public var profile: RecordJSON?
    public var state: VMState
    public var runId: RunID?
    // Spec is silent: the type of buildId; it names an image_builds id, kept as text.
    public var buildId: String?
    public var createdAt: EpochMicroseconds
    public var startedAt: EpochMicroseconds?
    public var stoppedAt: EpochMicroseconds?
    public var deleteAfter: EpochMicroseconds?

    public init(
        id: VMID, kind: VMKind, imageId: AnyImageID? = nil, guest: GuestOS,
        profile: RecordJSON? = nil, state: VMState, runId: RunID? = nil, buildId: String? = nil,
        createdAt: EpochMicroseconds, startedAt: EpochMicroseconds? = nil,
        stoppedAt: EpochMicroseconds? = nil, deleteAfter: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.kind = kind
        self.imageId = imageId
        self.guest = guest
        self.profile = profile
        self.state = state
        self.runId = runId
        self.buildId = buildId
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.stoppedAt = stoppedAt
        self.deleteAfter = deleteAfter
    }
}
