import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// The image key of spec 8.4 step 1 (plan task 3): GI-5 and GI-6, key half. Every
/// configuration goes through the v1 fold, whole validation and scope gate, as a run's does.
@Suite struct ImageKeyTests {
    // MARK: Helpers

    static let memory16GB: UInt64 = 16 << 30
    static let baseDigest = String(repeating: "a", count: 64)
    static let guestDigest = String(repeating: "b", count: 64)

    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let fixtures = repositoryRoot.appendingPathComponent("tests/fixtures/images/key")

    struct ParseFailure: Error, CustomStringConvertible {
        let diagnostics: [Diagnostic]
        var description: String {
            diagnostics.map { "\($0.keyPath): \($0.problem)" }.joined(separator: "\n")
        }
    }

    static func parse(_ text: String, file: String) throws -> ConfigNode {
        let outcome = YAMLPass.run(Data(text.utf8), fileURL: URL(fileURLWithPath: file))
        guard let document = outcome.document else {
            throw ParseFailure(diagnostics: outcome.diagnostics)
        }
        return document.root
    }

    /// The effective configuration of a run with a Project file `project`, an optional Global
    /// file and optional run overrides, through the v1 resolver's builder.
    static func config(project: String, global: String? = nil, run: String? = nil) throws
        -> EffectiveConfig
    {
        var levels = [
            LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: memory16GB))
        ]
        if let global {
            levels += LevelInput.levels(
                fromDocument: try parse(global, file: "/test/global.yaml"), kind: .global,
                agentID: nil)
        }
        levels += LevelInput.levels(
            fromDocument: try parse(project, file: "/test/project.yaml"), kind: .project,
            agentID: nil)
        if let run {
            levels.append(LevelInput(level: .run, tree: try parse(run, file: "/test/run.yaml")))
        }
        return try RunConfigResolver.builder.build(levels).config
    }

    /// `config(project:global:run:)` with JSON values, which YAML reads as flow syntax.
    static func config(project: JSONValue, global: JSONValue? = nil, run: JSONValue? = nil)
        throws -> EffectiveConfig
    {
        try config(
            project: CanonicalJSON.string(project),
            global: global.map { try CanonicalJSON.string($0) },
            run: run.map { try CanonicalJSON.string($0) })
    }

    static func key(
        _ config: EffectiveConfig, base: String = baseDigest, guest: String = guestDigest,
        format: Int = StepFormat.version
    ) throws -> String {
        try ImageKey.compute(
            config: config, baseImageDigest: base,
            guest: GuestBinary(appVersion: "0.1.0", sha256: guest), stepFormatVersion: format)
    }

    static func key(_ image: ConfigImage) throws -> String {
        try ImageKey.compute(
            ImageKey.Inputs(
                image: EffectiveImage(image), baseImageDigest: baseDigest,
                guestBinarySHA256: guestDigest))
    }

    /// A Project file of the v1 form of GI-1 (Q8), as JSON.
    static let baseProject: JSONValue = [
        "kind": "Project",
        "image": [
            "packages": ["apt": ["git", "curl"]],
            "steps": [
                ["name": "runtime", "run": "echo runtime"],
                ["name": "tool", "run": "echo tool", "timeout": "10m"],
            ],
            "verify": ["git --version"],
            "build": ["network": ["allow": [["id": "gh", "host": "github.com"]]]],
        ],
        "run": ["network": ["deny": ["bad.example.com"]]],
    ]

    /// `value` with `replacement` at `path`; mappings on the way are created.
    static func setting(_ path: [String], _ replacement: JSONValue, in value: JSONValue)
        -> JSONValue
    {
        guard let first = path.first else { return replacement }
        var members: [String: JSONValue] = [:]
        if case .object(let existing) = value { members = existing }
        members[first] = setting(Array(path.dropFirst()), replacement, in: members[first] ?? [:])
        return .object(members)
    }

    static func setting(_ dotted: String, _ replacement: JSONValue, in value: JSONValue)
        -> JSONValue
    {
        setting(dotted.split(separator: ".").map(String.init), replacement, in: value)
    }

    /// The paths of `keys` that are not a prefix of another path: the leaves.
    static func leaves(_ keys: [ConfigKeyInfo]) -> Set<String> {
        let paths = Set(keys.map(\.path))
        return paths.filter { path in !paths.contains { $0.hasPrefix(path + ".") } }
    }

    // MARK: Image keys

    /// An image-class change that v1 accepts: path and new value.
    struct Change: Sendable, CustomStringConvertible {
        let path: String
        let value: JSONValue
        let note: String
        var description: String { "\(path) (\(note))" }
    }

    static let acceptedImageChanges: [Change] = [
        Change(path: "image.disk", value: "64GB", note: "size"),
        Change(path: "image.rosetta", value: true, note: "on"),
        Change(path: "image.packages.apt", value: ["git", "curl", "jq"], note: "one more"),
        Change(path: "image.packages.apt", value: ["curl", "git"], note: "order"),
        Change(path: "image.packages.apt", value: ["git=1:2.43.0-1", "curl"], note: "pin"),
        Change(path: "image.packages.apt", value: ["git"], note: "one less"),
        Change(
            path: "image.steps",
            value: [
                ["name": "runtime 2", "run": "echo runtime"],
                ["name": "tool", "run": "echo tool", "timeout": "10m"],
            ], note: "name"),
        Change(
            path: "image.steps",
            value: [
                ["name": "runtime", "run": "echo other"],
                ["name": "tool", "run": "echo tool", "timeout": "10m"],
            ], note: "run"),
        Change(
            path: "image.steps",
            value: [
                ["name": "runtime", "run": "echo runtime"],
                ["name": "tool", "run": "echo tool", "timeout": "45m"],
            ], note: "timeout"),
        Change(
            path: "image.steps",
            value: [
                ["name": "tool", "run": "echo tool", "timeout": "10m"],
                ["name": "runtime", "run": "echo runtime"],
            ], note: "order"),
        Change(
            path: "image.steps",
            value: [["name": "runtime", "run": "echo runtime"]], note: "one less"),
        Change(path: "image.verify", value: ["git --version", "curl --version"], note: "more"),
        Change(path: "image.verify", value: ["git version"], note: "text"),
        Change(
            path: "image.build.network.allow",
            value: [["id": "gh", "host": "api.github.com"]], note: "host"),
        Change(
            path: "image.build.network.allow",
            value: [
                ["id": "gh", "host": "github.com"], ["id": "npm", "host": "registry.npmjs.org"],
            ],
            note: "one more rule"),
    ]

    /// Image-class keys v1 refuses (the scope gate of ADR 0006); the key still covers them.
    static let refusedImageChanges: [Change] = [
        Change(path: "image.os", value: "macos", note: "macOS guest"),
        Change(path: "image.base", value: "custom-base", note: "custom base"),
        Change(path: "image.packages.brew", value: ["wget"], note: "brew"),
        Change(path: "image.runtimes", value: ["node": "22.11.0"], note: "runtimes"),
        Change(
            path: "image.tools",
            value: [
                [
                    "name": "jq", "url": "https://example.com/jq",
                    "sha256": .string(String(repeating: "c", count: 64)),
                    "install": "install $DOWNLOAD /usr/local/bin/jq",
                ]
            ], note: "tools"),
        Change(path: "image.users", value: [["name": "dev", "uid": 1001]], note: "users"),
        Change(path: "image.env", value: ["A": "1"], note: "env"),
        Change(
            path: "image.files",
            value: [["from": "/Users/test/a.conf", "to": "/etc/a.conf", "mode": "0644"]],
            note: "files"),
    ]

    /// Image-class keys whose schema allows only the default: a change is impossible, and
    /// writing the default must not change the key (`explicitDefaultsEqualAbsentKeys`).
    static let singleValueImageKeys = ["image.distro", "image.arch", "image.build.network.mode"]

    @Test func everyImageKeyOfTheKeyTableIsCovered() {
        let imageKeys = Self.leaves(ConfigKeyTable.project.filter { $0.keyClass == .image })
        let covered = Set(
            (Self.acceptedImageChanges + Self.refusedImageChanges).map(\.path)
                + Self.singleValueImageKeys)
        #expect(
            imageKeys.subtracting(covered).isEmpty, "not covered: \(imageKeys.subtracting(covered))"
        )
        #expect(
            covered.subtracting(imageKeys).isEmpty,
            "not in the table: \(covered.subtracting(imageKeys))")
    }

    @Test(arguments: acceptedImageChanges)
    func anAcceptedImageChangeChangesTheKey(_ change: Change) throws {
        let before = try Self.config(project: Self.baseProject)
        let after = try Self.config(
            project: Self.setting(change.path, change.value, in: Self.baseProject))
        #expect(try Self.key(before) != Self.key(after))
    }

    @Test(arguments: refusedImageChanges)
    func aRefusedImageChangeIsRefusedAndStillChangesTheKey(_ change: Change) throws {
        let project = Self.setting(change.path, change.value, in: Self.baseProject)
        #expect(throws: AviaryError.self) { try Self.config(project: project) }

        // The key covers every key of 8.5, whether or not v1 builds it.
        let typed = try CanonicalJSON.encode(
            Self.setting(
                Array(change.path.split(separator: ".").dropFirst().map(String.init)),
                change.value, in: [:]))
        let image = try JSONDecoder().decode(ConfigImage.self, from: typed)
        #expect(try Self.key(image) != Self.key(ConfigImage()))
    }

    // MARK: Run keys

    struct RunChange: Sendable, CustomStringConvertible {
        enum Where: Sendable { case global, project, run }
        let path: String
        let value: JSONValue
        let level: Where
        let acceptedInV1: Bool
        var description: String { path }
    }

    static func run(_ path: String, _ value: JSONValue, _ level: RunChange.Where = .project)
        -> RunChange
    {
        RunChange(path: path, value: value, level: level, acceptedInV1: true)
    }

    static func refused(_ path: String, _ value: JSONValue) -> RunChange {
        RunChange(path: path, value: value, level: .project, acceptedInV1: false)
    }

    /// One change per run key of the key table. A change v1 refuses is marked so; its test
    /// checks that the gate refuses it.
    static let runChanges: [RunChange] = [
        run("run.agent.args", ["--verbose"]),
        refused("run.agent.importSettings", true),
        // The default is true (amendment C66), so the change is false.
        run("run.agent.skipPermissions", false),
        run("run.agent.model", "opus"),
        run("run.agent.effort", "high"),
        // Amendment C46: the MCP allowlist reaches the run, never the image key.
        run("run.agent.mcp.allow", ["github"]),
        run("run.agent.signIn", "api-key"),
        run("run.agent.hookSet", "aviary-context"),
        refused("run.changes.apply", "automatic"),
        refused("run.changes.limits.maxBytes", "10 MB"),
        refused("run.changes.limits.maxDeletionPercent", 10),
        refused("run.changes.limits.maxDeletions", 10),
        refused("run.changes.limits.maxFiles", 10),
        run("run.changes.openReviewWindow", false),
        run("run.changes.protected", ["secrets/**"]),
        run("run.changes.protectedDefaults", false, .global),
        // Amendment C45: the context keys reach the run, never the image key.
        run("run.context.size", "200000"),
        run("run.context.warnAt", 60),
        run("run.context.actAt", 95),
        // Amendment C47: compact and pause are accepted.
        run("run.context.atAct", "compact"),
        refused("run.changes.review", "turn-end"),
        run("run.env", ["A": "1"]),
        refused("run.filesystem.direct.snapshot", false),
        refused("run.filesystem.mode", "direct"),
        run("run.filesystem.vmLocal", [".venv"]),
        run("run.filesystem.volumes", ["/Users/someone/shared"]),
        refused("run.guest.user", "root"),
        run("run.image.version", 3, .run),
        run("run.network.allow", [["id": "npm", "host": "registry.npmjs.org"]]),
        run("run.network.allowPrivate", ["10.1.0.0/16"]),
        run("run.network.blockAddresses", ["203.0.113.0/24"]),
        run("run.network.blockCountries", ["IR"]),
        run("run.network.deny", ["other.example.com"]),
        run("run.network.disable", ["gh"]),
        run("run.network.mode", "open"),
        refused("run.network.quic", true),
        run("run.network.recordBodies", false),
        refused("run.network.registry.cooldownDays", 3),
        refused("run.network.registry.installScripts", false),
        run("run.network.tlsPassthrough", ["pinned.example.com"]),
        run("run.ports", ["8080:80"]),
        run("run.profile", "open-network"),
        run("run.security.exclude", ["private-notes/**"]),
        run("run.vm.cpus", 2),
        run("run.vm.memory", "8GB"),
        run("run.vm.profile", "large"),
    ]

    /// Global settings outside `run` that 8.5 also lists as "No": security and monitoring,
    /// and the settings of images and VMs themselves.
    static let globalChanges: [RunChange] = [
        run("security.terminalFilter", false, .global),
        run("images.keepVersions", 3, .global),
        run("images.maxAgeDays", 7, .global),
        run("images.autoRebuild", false, .global),
        run("vm.memoryBudgetPercent", 50, .global),
        run("storage.keepRunsDays", 3, .global),
        // Amendment C45: the auto levels change the run's settings, never the image key.
        run("auto.context", "suggest", .global),
        run("auto.memory", "suggest", .global),
        run("auto.model", "suggest", .global),
        run("auto.context", "suggest"),
        run("run.context.size", "300000", .run),
    ]

    @Test func everyRunKeyOfTheKeyTableIsCovered() {
        let runKeys = Self.leaves(
            ConfigKeyTable.project.filter { $0.keyClass == .run && $0.path.hasPrefix("run.") })
        let covered = Set(Self.runChanges.map(\.path))
        #expect(
            runKeys.subtracting(covered).isEmpty, "not covered: \(runKeys.subtracting(covered))")
        #expect(
            covered.subtracting(runKeys).isEmpty,
            "not in the table: \(covered.subtracting(runKeys))")
    }

    @Test(arguments: runChanges + globalChanges)
    func aRunChangeLeavesTheKey(_ change: RunChange) throws {
        let before = try Self.config(project: Self.baseProject)
        let build: () throws -> EffectiveConfig = {
            switch change.level {
            case .project:
                return try Self.config(
                    project: Self.setting(change.path, change.value, in: Self.baseProject))
            case .global:
                return try Self.config(
                    project: Self.baseProject,
                    global: Self.setting(change.path, change.value, in: ["kind": "Global"]))
            case .run:
                return try Self.config(
                    project: Self.baseProject,
                    run: Self.setting(change.path, change.value, in: [:]))
            }
        }
        guard change.acceptedInV1 else {
            #expect(throws: AviaryError.self) { try build() }
            return
        }
        let after = try build()
        // The change reached the effective configuration ...
        #expect(after.configHash != before.configHash)
        // ... and not the image key.
        #expect(try Self.key(after) == Self.key(before))
    }

    /// Amendment C45: the context and auto keys, all set at once at every level that may set
    /// them, leave the image key as it is.
    @Test func contextAndAutoKeysLeaveTheKey() throws {
        let before = try Self.config(project: Self.baseProject)
        let context: JSONValue = ["size": "250000", "warnAt": 55, "actAt": 65, "atAct": "notify"]
        let auto: JSONValue = [
            "context": "suggest", "memory": "suggest", "model": "suggest", "provider": "rules",
        ]
        let project = Self.setting(
            "auto", auto, in: Self.setting("run.context", context, in: Self.baseProject))
        let global = Self.setting(
            "auto", auto, in: Self.setting("run.context", context, in: ["kind": "Global"]))
        let run = Self.setting("run.context", ["size": "auto", "atAct": "notify"], in: [:])
        let after = try Self.config(project: project, global: global, run: run)
        #expect(after.configHash != before.configHash)
        #expect(after.run.context?.warnAt == 55)
        #expect(after.settings.auto?.memory == .suggest)
        #expect(try Self.key(after) == Self.key(before))
    }

    // MARK: Other inputs

    @Test func baseDigestGuestDigestAndStepFormatEachChangeTheKey() throws {
        let config = try Self.config(project: Self.baseProject)
        let key = try Self.key(config)
        #expect(try Self.key(config, base: String(repeating: "c", count: 64)) != key)
        #expect(try Self.key(config, guest: String(repeating: "c", count: 64)) != key)
        #expect(try Self.key(config, format: StepFormat.version + 1) != key)
    }

    @Test func theSameInputsGiveTheSameKey() throws {
        let first = try Self.key(Self.config(project: Self.baseProject))
        let second = try Self.key(Self.config(project: Self.baseProject))
        #expect(first == second)
        #expect(ContentHash.isSHA256Hex(first))
    }

    @Test func badDigestsAreRefused() throws {
        let image = try EffectiveImage(ConfigImage())
        for (base, guest) in [
            ("ABC", Self.guestDigest), (Self.baseDigest, ""),
            (String(repeating: "A", count: 64), Self.guestDigest),
        ] {
            #expect(throws: AviaryError.self) {
                try ImageKey.compute(
                    ImageKey.Inputs(image: image, baseImageDigest: base, guestBinarySHA256: guest))
            }
        }
        #expect(throws: AviaryError.self) {
            try ImageKey.compute(
                ImageKey.Inputs(
                    image: image, baseImageDigest: Self.baseDigest,
                    guestBinarySHA256: Self.guestDigest, stepFormatVersion: 0))
        }
    }

    @Test func keyOrderAndCommentsDoNotMatter() throws {
        let plain = """
            kind: Project
            image:
              disk: 64GB
              packages:
                apt: [git, curl]
              steps:
                - name: runtime
                  run: echo runtime
                  timeout: 10m
              verify:
                - git --version
            """
        let reordered = """
            # The image of this project.
            image:
              verify:
                - git --version   # checks git
              steps:
                - timeout: 10m
                  run: echo runtime
                  name: runtime
              packages:
                apt:
                  - git
                  - curl
              # Bigger than the default.
              disk: 64GB
            kind: Project
            """
        #expect(
            try Self.key(Self.config(project: plain)) == Self.key(Self.config(project: reordered)))
    }

    /// Pairs of Project files that differ only in writing a default (R8).
    static let explicitDefaults: [(String, JSONValue)] = [
        ("image.os", "linux"),
        ("image.distro", "ubuntu-24.04"),
        ("image.arch", "arm64"),
        ("image.base", "ubuntu-24.04"),
        ("image.disk", "100GB"),
        ("image.disk", "100 GB"),
        ("image.disk", "102400MB"),
        ("image.rosetta", false),
        ("image.build.network.mode", "allowlist"),
        ("image.packages.apt", []),
        ("image.steps", []),
        ("image.verify", []),
        ("image.build.network.allow", []),
    ]

    @Test func explicitDefaultsEqualAbsentKeys() throws {
        let absent: JSONValue = ["kind": "Project"]
        let absentKey = try Self.key(Self.config(project: absent))
        for (path, value) in Self.explicitDefaults {
            let written = try Self.config(project: Self.setting(path, value, in: absent))
            #expect(try Self.key(written) == absentKey, "\(path): \(value)")
        }
        // An empty image section and an empty package section are the same as none.
        #expect(try Self.key(Self.config(project: ["kind": "Project", "image": [:]])) == absentKey)
        #expect(
            try Self.key(Self.config(project: ["kind": "Project", "image": ["packages": [:]]]))
                == absentKey)
        // A step timeout of 30 minutes, written or not.
        let step = { (timeout: JSONValue?) -> JSONValue in
            var item: [String: JSONValue] = ["name": "a", "run": "true"]
            if let timeout { item["timeout"] = timeout }
            return ["kind": "Project", "image": ["steps": [.object(item)]]]
        }
        let noTimeout = try Self.key(Self.config(project: step(nil)))
        #expect(try Self.key(Self.config(project: step("30m"))) == noTimeout)
        #expect(try Self.key(Self.config(project: step("1800s"))) == noTimeout)
        #expect(try Self.key(Self.config(project: step("31m"))) != noTimeout)
    }

    /// The key of a fixed configuration is pinned, so a change to its form cannot slip in
    /// without a new step format version or a deliberate change here.
    @Test func theKeyDocumentMatchesTheFixture() throws {
        let yaml = try String(
            contentsOf: Self.fixtures.appendingPathComponent("project.yaml"), encoding: .utf8)
        let expected = try Data(contentsOf: Self.fixtures.appendingPathComponent("document.json"))
        let config = try Self.config(project: yaml)
        let document = try ImageKey.document(
            ImageKey.Inputs(
                image: EffectiveImage(config), baseImageDigest: Self.baseDigest,
                guestBinarySHA256: Self.guestDigest))
        let bytes = try CanonicalJSON.encode(document)
        #expect(
            String(decoding: bytes, as: UTF8.self)
                == String(decoding: expected, as: UTF8.self).trimmingCharacters(in: .newlines))
        #expect(try Self.key(config) == ContentHash.sha256Hex(bytes))
    }

    // MARK: Effective image values

    @Test func sizesAreReadInBinaryUnits() throws {
        #expect(try EffectiveImage.sizeBytes("1MB", key: "k") == 1 << 20)
        #expect(try EffectiveImage.sizeBytes("20 MB", key: "k") == 20 << 20)
        #expect(try EffectiveImage.sizeBytes("100GB", key: "k") == 100 << 30)
        for bad in ["", "GB", "0GB", "01GB", "1 gb", "1TB", "1  GB", "-1GB", "99999999999999GB"] {
            #expect(throws: AviaryError.self, "\(bad)") {
                try EffectiveImage.sizeBytes(bad, key: "k")
            }
        }
    }

    @Test func defaultsAreApplied() throws {
        let image = try EffectiveImage(ConfigImage())
        #expect(image.os == .linux)
        #expect(image.distro == "ubuntu-24.04")
        #expect(image.base == "ubuntu-24.04")
        #expect(image.arch == "arm64")
        #expect(image.diskBytes == 100 << 30)
        #expect(image.rosetta == false)
        #expect(image.buildNetworkMode == .allowlist)
        #expect(image.steps.isEmpty && image.aptPackages.isEmpty && image.verify.isEmpty)
    }

    // MARK: Guest binary (Q12)

    @Test func guestVersionIsAppVersionAndTwelveDigits() throws {
        let digest = "0123456789abcdef" + String(repeating: "0", count: 48)
        let guest = try GuestBinary(appVersion: "0.1.0", sha256: digest)
        #expect(guest.version == "0.1.0+0123456789ab")
        #expect(throws: AviaryError.self) { try GuestBinary(appVersion: "", sha256: digest) }
        #expect(throws: AviaryError.self) {
            try GuestBinary(appVersion: "0.1.0", sha256: digest.uppercased())
        }
    }

    @Test func guestDigestIsReadFromTheFile() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-imagekey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("aviary-guest")
        // More than one read piece, so the streaming path is used.
        var bytes = Data(count: (1 << 20) * 2 + 17)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31) }
        try bytes.write(to: file)
        let guest = try GuestBinary.read(at: file, appVersion: "0.1.0")
        #expect(guest.sha256 == ContentHash.sha256Hex(bytes))
        #expect(throws: AviaryError.self) {
            try GuestBinary.read(at: folder.appendingPathComponent("missing"), appVersion: "0.1.0")
        }
    }
}
