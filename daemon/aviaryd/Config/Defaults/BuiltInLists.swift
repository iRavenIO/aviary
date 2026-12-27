/// One pattern of the protected-file defaults.
public struct ProtectedPattern: Sendable, Hashable {
    /// The groups, in its order.
    public enum Group: String, Sendable, Hashable, CaseIterable {
        /// Agent and editor configuration.
        case agentAndEditor = "agent and editor configuration"
        /// Git and CI.
        case gitAndCI = "git and CI"
        /// Build and run.
        case buildAndRun = "build and run"
        /// Dependency locks, which decide what code an install runs.
        case dependencyLocks = "dependency locks"
    }

    /// The pattern writes it.
    public let pattern: String
    /// The group it is listed under.
    public let group: Group
    /// True for the patterns added only in Direct mount (`.git/hooks/**`, `.git/config`).
    public let directMountOnly: Bool

    /// A protected pattern.
    public init(_ pattern: String, group: Group, directMountOnly: Bool = false) {
        self.pattern = pattern
        self.group = group
        self.directMountOnly = directMountOnly
    }
}

/// A file property that makes a file protected whatever its name (last item).
public enum ProtectedCondition: String, Sendable, Hashable, CaseIterable {
    /// Any file that gains the executable bit.
    case gainsExecutableBit = "gains the executable bit"
    /// Any symlink.
    case symlink
    /// Any file flagged for hidden characters.
    case hiddenCharacters = "flagged for hidden characters"
}

/// One pattern of the built-in excluded files.
public struct ExcludePattern: Sendable, Hashable {
    /// The pattern writes it.
    public let pattern: String
    /// Names that match the pattern but are not excluded (`.env.example` and its kin).
    public let exceptions: [String]
    /// True when the file is excluded only if it contains an auth token (`.npmrc`, `.pypirc`,
    /// `.yarnrc.yml`).
    public let onlyWithAuthToken: Bool
    /// Always true: configuration can add patterns but never remove these.
    public var unremovable: Bool { true }

    /// A built-in exclude pattern.
    public init(_ pattern: String, exceptions: [String] = [], onlyWithAuthToken: Bool = false) {
        self.pattern = pattern
        self.exceptions = exceptions
        self.onlyWithAuthToken = onlyWithAuthToken
    }
}

/// The built-in lists that configuration keys add to or replace, from `shared/defaults`.
public enum BuiltInLists {
    /// The dependency folders kept on the VM's own disk. The default of
    /// `run.filesystem.vmLocal`, which replaces the list when set.
    public static let vmLocal: [String] = BuiltInData.shared.strings("run", "filesystem", "vmLocal")

    /// The countries blocked from the start, the
    /// default of `run.network.blockCountries`, which replaces the list when set.
    public static let blockedCountries: [String] =
        BuiltInData.shared.strings("run", "network", "blockCountries")

    /// The protected-file defaults. `run.changes.protected` adds to them; they stay
    /// unless Global sets `run.changes.protectedDefaults: false`, so they are not unremovable.
    public static let protectedDefaults: [ProtectedPattern] = BuiltInData.shared.protected

    /// The file properties that make any file protected whatever its name.
    // Spec is silent on whether protectedDefaults: false also drops these conditions; they are
    // kept apart from the pattern list so the reader of that key can decide.
    public static let protectedConditions: [ProtectedCondition] = ProtectedCondition.allCases

    /// Files that never enter a workspace. `run.security.exclude` adds patterns;
    /// none of these can be removed.
    public static let excludes: [ExcludePattern] = BuiltInData.shared.excludes
}
