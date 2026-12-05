/// One pattern of the protected-file defaults of spec 9.7.
public struct ProtectedPattern: Sendable, Hashable {
    /// The groups of spec 9.7, in its order.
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

    /// The pattern as spec 9.7 writes it.
    public let pattern: String
    /// The group it is listed under.
    public let group: Group
    /// True for the patterns spec 9.7 adds only in Direct mount (`.git/hooks/**`, `.git/config`).
    public let directMountOnly: Bool

    /// A protected pattern.
    public init(_ pattern: String, group: Group, directMountOnly: Bool = false) {
        self.pattern = pattern
        self.group = group
        self.directMountOnly = directMountOnly
    }
}

/// A file property that makes a file protected whatever its name (spec 9.7, last item).
public enum ProtectedCondition: String, Sendable, Hashable, CaseIterable {
    /// Any file that gains the executable bit.
    case gainsExecutableBit = "gains the executable bit"
    /// Any symlink.
    case symlink
    /// Any file flagged for hidden characters (spec 9.6).
    case hiddenCharacters = "flagged for hidden characters"
}

/// One pattern of the built-in excluded files of spec 9.11.
public struct ExcludePattern: Sendable, Hashable {
    /// The pattern as spec 9.11 writes it.
    public let pattern: String
    /// Names that match the pattern but are not excluded (`.env.example` and its kin).
    public let exceptions: [String]
    /// True when the file is excluded only if it contains an auth token (`.npmrc`, `.pypirc`,
    /// `.yarnrc.yml`).
    public let onlyWithAuthToken: Bool
    /// Always true: configuration can add patterns but never remove these (MC-11).
    public var unremovable: Bool { true }

    /// A built-in exclude pattern.
    public init(_ pattern: String, exceptions: [String] = [], onlyWithAuthToken: Bool = false) {
        self.pattern = pattern
        self.exceptions = exceptions
        self.onlyWithAuthToken = onlyWithAuthToken
    }
}

/// The built-in lists that configuration keys add to or replace.
public enum BuiltInLists {
    /// Spec 9.4: the dependency folders kept on the VM's own disk. The default of
    /// `run.filesystem.vmLocal`, which replaces the list when set (spec 13.4).
    public static let vmLocal: [String] = [
        "node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__",
        ".pytest_cache",
    ]

    /// Ruling M4 of M5 wave 13 (amendment C42): the countries blocked from the start, the
    /// default of `run.network.blockCountries`, which replaces the list when set.
    public static let blockedCountries: [String] = ["KP"]

    /// Spec 9.7: the protected-file defaults. `run.changes.protected` adds to them; they stay
    /// unless Global sets `run.changes.protectedDefaults: false`, so they are not unremovable.
    public static let protectedDefaults: [ProtectedPattern] = {
        let agent: [String] = [
            "CLAUDE.md", "AGENTS.md", ".claude/**", ".codex/**", ".factory/**", ".mcp.json",
            ".cursor/**", ".vscode/**", ".idea/**", ".zed/**",
        ]
        let git: [String] = [
            ".gitattributes", ".gitmodules", ".github/workflows/**", ".gitlab-ci.yml",
            ".circleci/**", "Jenkinsfile", ".buildkite/**", ".husky/**",
            ".pre-commit-config.yaml", "lefthook.yml",
        ]
        let gitDirectOnly: [String] = [".git/hooks/**", ".git/config"]
        let build: [String] = [
            "package.json", "Makefile", "*.mk", "justfile", "Taskfile.yml", ".envrc", "setup.py",
            "pyproject.toml", "build.gradle*", "settings.gradle*", "Podfile", "Package.swift",
            "*.pbxproj", "*.xcscheme", "Dockerfile*", "docker-compose*.yml", "compose*.yml",
        ]
        let locks: [String] = [
            "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock*", "Cargo.lock",
            "uv.lock", "poetry.lock", "Pipfile.lock", "Gemfile.lock", "go.sum",
            "Package.resolved", "Podfile.lock",
        ]
        return agent.map { ProtectedPattern($0, group: .agentAndEditor) }
            + git.map { ProtectedPattern($0, group: .gitAndCI) }
            + gitDirectOnly.map { ProtectedPattern($0, group: .gitAndCI, directMountOnly: true) }
            + build.map { ProtectedPattern($0, group: .buildAndRun) }
            + locks.map { ProtectedPattern($0, group: .dependencyLocks) }
    }()

    /// Spec 9.7: the file properties that make any file protected whatever its name.
    // Spec is silent on whether protectedDefaults: false also drops these conditions; they are
    // kept apart from the pattern list so the reader of that key can decide.
    public static let protectedConditions: [ProtectedCondition] = ProtectedCondition.allCases

    /// Spec 9.11: files that never enter a workspace. `run.security.exclude` adds patterns;
    /// none of these can be removed (MC-11).
    public static let excludes: [ExcludePattern] = [
        ExcludePattern(".env"),
        ExcludePattern(".env.*", exceptions: [".env.example", ".env.sample", ".env.template"]),
        ExcludePattern("*.pem"),
        ExcludePattern("*.key"),
        ExcludePattern("*.p12"),
        ExcludePattern("*.pfx"),
        ExcludePattern("*.jks"),
        ExcludePattern("*.keystore"),
        ExcludePattern("id_rsa*"),
        ExcludePattern("id_ecdsa*"),
        ExcludePattern("id_ed25519*"),
        ExcludePattern(".netrc"),
        ExcludePattern(".git-credentials"),
        ExcludePattern(".npmrc", onlyWithAuthToken: true),
        ExcludePattern(".pypirc", onlyWithAuthToken: true),
        ExcludePattern(".yarnrc.yml", onlyWithAuthToken: true),
    ]
}
