import AviaryKit

/// How a profile sets change handling (spec 7.3, last column).
public enum ChangeHandling: Sendable, Hashable {
    /// The profile sets `run.changes.apply` to this mode.
    case apply(ChangeApplyMode)
    /// The profile writes straight to the project, so `run.changes.apply` has no effect.
    /// The key is kept and shown as "not applicable" with the reason (spec 13.3).
    case notApplicable(reason: String)

    /// The reason shown beside `run.changes.apply` under `run.filesystem.mode: direct`.
    public static let directWritesReason = "direct writes"
}

/// The four dimensions a security profile sets (spec 7.2, 7.3).
public struct ProfileDimensions: Sendable, Hashable {
    /// `run.filesystem.mode`.
    public let filesystemMode: FilesystemMode
    /// `run.network.mode`.
    public let networkMode: NetworkMode
    /// `run.guest.user`.
    public let guestUser: GuestUser
    /// `run.changes.apply`, or not applicable.
    public let changeHandling: ChangeHandling

    /// A set of four dimension values.
    public init(
        filesystemMode: FilesystemMode, networkMode: NetworkMode, guestUser: GuestUser,
        changeHandling: ChangeHandling
    ) {
        self.filesystemMode = filesystemMode
        self.networkMode = networkMode
        self.guestUser = guestUser
        self.changeHandling = changeHandling
    }
}

/// A security profile of spec 7.3, the value of `run.profile`.
///
/// All four profiles are kept here, so the data model does not assume the first version's
/// scope. Version 1 offers only `strict` and `open-network` (ADR 0006); refusing the other two
/// is the version gate's job, not this type's.
public enum SecurityProfile: String, Sendable, Hashable, CaseIterable, Codable {
    /// Isolated workspace, allowlist network, user `agent`, manual change handling.
    case strict
    /// Isolated workspace, open network, user `agent`, manual change handling.
    case openNetwork = "open-network"
    /// Direct mount, open network, user `agent`; change handling not applicable.
    case direct
    /// Direct mount, open network, user `root`; change handling not applicable.
    case fullAccess = "full-access"

    /// The profile of the built-in defaults (spec 7.3 "strict (default)", 13.3 level 1).
    public static let builtInDefault: SecurityProfile = .strict

    /// The key paths of the four dimensions, in the column order of spec 7.3. A later level's
    /// profile replaces all four (spec 13.3).
    public static let dimensionKeys: [KeyPath] = [
        KeyPath(keys: "run", "filesystem", "mode"),
        KeyPath(keys: "run", "network", "mode"),
        KeyPath(keys: "run", "guest", "user"),
        KeyPath(keys: "run", "changes", "apply"),
    ]

    /// The row of this profile in the table of spec 7.3.
    public var dimensions: ProfileDimensions {
        switch self {
        case .strict:
            return ProfileDimensions(
                filesystemMode: .isolated, networkMode: .allowlist, guestUser: .agent,
                changeHandling: .apply(.manual))
        case .openNetwork:
            return ProfileDimensions(
                filesystemMode: .isolated, networkMode: .open, guestUser: .agent,
                changeHandling: .apply(.manual))
        case .direct:
            return ProfileDimensions(
                filesystemMode: .direct, networkMode: .open, guestUser: .agent,
                changeHandling: .notApplicable(reason: ChangeHandling.directWritesReason))
        case .fullAccess:
            return ProfileDimensions(
                filesystemMode: .direct, networkMode: .open, guestUser: .root,
                changeHandling: .notApplicable(reason: ChangeHandling.directWritesReason))
        }
    }

    /// The keys this profile sets when it expands at a level (spec 13.3), with their values.
    /// `run.changes.apply` is left out where change handling is not applicable.
    public var expansion: [(key: KeyPath, value: String)] {
        let d = dimensions
        var out: [(key: KeyPath, value: String)] = [
            (Self.dimensionKeys[0], d.filesystemMode.rawValue),
            (Self.dimensionKeys[1], d.networkMode.rawValue),
            (Self.dimensionKeys[2], d.guestUser.name),
        ]
        if case .apply(let mode) = d.changeHandling {
            out.append((Self.dimensionKeys[3], mode.rawValue))
        }
        return out
    }

    /// The profile whose four dimensions match these effective values, or `nil` for any other
    /// mix, which the UI shows as Custom (spec 7.3). Under a direct mount the change handling
    /// is not applicable, so `changeApply` is not compared there.
    public static func matching(
        filesystemMode: FilesystemMode, networkMode: NetworkMode, guestUser: GuestUser,
        changeApply: ChangeApplyMode?
    ) -> SecurityProfile? {
        allCases.first { profile in
            let d = profile.dimensions
            guard d.filesystemMode == filesystemMode, d.networkMode == networkMode,
                d.guestUser == guestUser
            else { return false }
            switch d.changeHandling {
            case .apply(let mode): return changeApply == mode
            case .notApplicable: return true
            }
        }
    }
}
