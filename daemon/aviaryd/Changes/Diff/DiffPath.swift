import Darwin
import Foundation

/// A path from av-diff, kept as its raw bytes (H7: paths are compared as bytes).
///
/// A path that is valid UTF-8 arrives in `path`; any other arrives in `pathBase64`, as the
/// helper defines it (`wire.go`, `Change`). Such a path is never applied (the helper marks it
/// `notAppliable`), and it is stored under `storedKey`.
public struct DiffPath: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// Spec is silent: the stored form of a path that is not UTF-8. It starts with `/`, which
    /// no accepted UTF-8 path does, so it never equals another stored path, and SafeFS refuses
    /// it as absolute should it ever reach an apply.
    public static let storedPrefix = "/base64:"

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// The text when the bytes are valid UTF-8.
    public var text: String? {
        String(validating: bytes, as: UTF8.self)
    }

    /// The value of `changes.path`.
    public var storedKey: String {
        text ?? Self.storedPrefix + Data(bytes).base64EncodedString()
    }

    public var description: String { storedKey }

    /// The raw bytes of a stored path: the inverse of `storedKey`.
    public static func bytes(ofStored stored: String) -> [UInt8]? {
        guard stored.hasPrefix(storedPrefix) else { return Array(stored.utf8) }
        return Data(base64Encoded: String(stored.dropFirst(storedPrefix.count))).map(Array.init)
    }

    /// The parts, split at `/`.
    var parts: [ArraySlice<UInt8>] {
        bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    }

    /// The H7 path checks: not empty, at most `maxPathBytes`, no NUL, no leading slash, no
    /// empty, `.` or `..` part, no part over 255 bytes, and no part that is `.git` in any
    /// letter case. Returns the reason for a refusal, or nil.
    func refusal() -> String? {
        if bytes.isEmpty { return "the path is empty" }
        if bytes.count > DiffLimits.maxPathBytes { return "the path is too long" }
        if bytes.contains(0) { return "the path holds a NUL byte" }
        if bytes[0] == UInt8(ascii: "/") { return "the path is absolute" }
        for part in parts {
            if part.isEmpty { return "the path has an empty part" }
            if part.elementsEqual(Array(".".utf8)) || part.elementsEqual(Array("..".utf8)) {
                return "the path has a dot part"
            }
            // Spec is silent: av-diff marks such a name notAppliable; the daemon refuses it,
            // as H7 asks, since APFS cannot hold it anyway.
            if part.count > DiffLimits.maxNameBytes { return "a name is longer than 255 bytes" }
            if Self.isGitName(part) { return "the path has a part named .git" }
        }
        return nil
    }

    /// True for `.git` in any letter case, ASCII or Unicode folding, with default-ignorable
    /// code points left out: the SafeFS test, shared so the record is refused here and not
    /// first during an apply (reviews A-4, B-5).
    static func isGitName(_ part: ArraySlice<UInt8>) -> Bool {
        guard let text = String(validating: part, as: UTF8.self) else { return false }
        return ProjectRoot.isGit(text)
    }

    /// The name a case-insensitive, normalisation-insensitive volume sees (H20, AI-6).
    static func fold(_ text: String) -> [UInt8] {
        Array(
            text.folding(options: [.caseInsensitive], locale: nil)
                .decomposedStringWithCanonicalMapping.utf8)
    }

    /// The key two paths collide on: folded text, or the raw bytes when not UTF-8.
    var foldKey: [UInt8] {
        guard let text else { return bytes }
        return Self.fold(text)
    }

    /// True when the path holds a character H15 flags as hidden: bidirectional controls,
    /// zero-width characters, C0 and C1 controls (tab, newline and carriage return included,
    /// since a name never needs them). A path that is not UTF-8 counts as hidden.
    public var hasHiddenCharacters: Bool {
        guard let text else { return true }
        return text.unicodeScalars.contains(where: Self.isHidden)
    }

    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00..<0x20, 0x7F...0x9F: true
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }
}

/// The protected paths of spec 9.7 and `run.changes.protected` (H15, survey lines 62 to 68).
///
/// Spec is silent on the grammar. Chosen: case is ignored, as on the default volume; a
/// pattern without a slash matches the last name at any depth; a pattern with a slash matches
/// at any depth too (so `sub/.claude/x` is protected), unless it starts with `/`, which
/// anchors it at the root; `**` stands for any number of parts, `*`, `?` and `[...]` work
/// inside one part. Matching more is the safe side: a protected file is only reviewed by hand.
public struct ProtectedPaths: Sendable {
    public static let defaults: [String] = [
        // Agent and editor configuration.
        "CLAUDE.md", "AGENTS.md", ".claude/**", ".codex/**", ".factory/**", ".mcp.json",
        ".cursor/**", ".vscode/**", ".idea/**", ".zed/**",
        // Git and CI.
        ".gitattributes", ".gitmodules", ".github/workflows/**", ".gitlab-ci.yml",
        ".circleci/**", "Jenkinsfile", ".buildkite/**", ".husky/**",
        ".pre-commit-config.yaml", "lefthook.yml",
        // Build and run.
        "package.json", "Makefile", "*.mk", "justfile", "Taskfile.yml", ".envrc", "setup.py",
        "pyproject.toml", "build.gradle*", "settings.gradle*", "Podfile", "Package.swift",
        "*.pbxproj", "*.xcscheme", "Dockerfile*", "docker-compose*.yml", "compose*.yml",
        // Dependency locks.
        "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock*", "Cargo.lock",
        "uv.lock", "poetry.lock", "Pipfile.lock", "Gemfile.lock", "go.sum", "Package.resolved",
        "Podfile.lock",
    ]

    private struct Compiled: Sendable {
        let parts: [String]
        let anchored: Bool
    }

    private let compiled: [Compiled]

    /// `extra` is `run.changes.protected`; `includeDefaults` is
    /// `run.changes.protectedDefaults` (true unless Global sets false, spec 13.3).
    public init(extra: [String] = [], includeDefaults: Bool = true) {
        let all = (includeDefaults ? Self.defaults : []) + extra
        compiled = all.compactMap { raw in
            var text = raw.trimmingCharacters(in: .whitespaces)
            while text.hasPrefix("./") { text.removeFirst(2) }
            let anchored = text.hasPrefix("/")
            while text.hasPrefix("/") { text.removeFirst() }
            while text.hasSuffix("/") { text.removeLast() }
            let parts = text.split(separator: "/").map { Self.folded(String($0)) }
            return parts.isEmpty ? nil : Compiled(parts: parts, anchored: anchored)
        }
    }

    /// True when `path` matches a pattern. A path that is not UTF-8 is never matched here;
    /// it is never appliable anyway.
    public func matches(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for pattern in compiled {
            if pattern.parts.count == 1 && pattern.parts[0] != "**" && !pattern.anchored {
                if Self.part(pattern.parts[0], parts[parts.count - 1]) { return true }
                continue
            }
            let starts = pattern.anchored ? 0..<1 : 0..<parts.count
            for start in starts where Self.match(pattern.parts[...], parts[start...]) {
                return true
            }
        }
        return false
    }

    private static func match(_ pattern: ArraySlice<String>, _ parts: ArraySlice<String>) -> Bool {
        guard let first = pattern.first else { return parts.isEmpty }
        if first == "**" {
            let rest = pattern.dropFirst()
            if rest.isEmpty { return true }
            var tail = parts
            while true {
                if match(rest, tail) { return true }
                guard !tail.isEmpty else { return false }
                tail = tail.dropFirst()
            }
        }
        guard let head = parts.first, part(first, head) else { return false }
        return match(pattern.dropFirst(), parts.dropFirst())
    }

    /// `pattern` is folded already (in `init`). `fnmatch` folds ASCII only, so the name is
    /// folded first with the fold collisions use: `Ma<U+212A>efile` (Kelvin sign) is found as
    /// `Makefile` on a volume that ignores case, and is protected as well (review B-13).
    private static func part(_ pattern: String, _ name: String) -> Bool {
        fnmatch(pattern, folded(name), FNM_CASEFOLD) == 0
    }

    private static func folded(_ text: String) -> String {
        String(decoding: DiffPath.fold(text), as: UTF8.self)
    }
}
