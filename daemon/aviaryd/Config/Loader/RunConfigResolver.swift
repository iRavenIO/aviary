import AviaryKit
import Foundation

/// The policy a run started with, as the run records it.
public struct PolicyStamp: Sendable, Equatable, Codable {
    public let id: String
    public let version: Int
    public let source: PolicySourceKind
    /// The SHA-384 of the policy file's exact bytes.
    public let sha384: String

    /// When the server's document was fetched.
    public let fetchedAt: EpochMicroseconds?
    /// Every document that took part, when more than one did.
    public let layers: [PolicyPart]?

    public init(_ policy: ActivePolicy) {
        let first = policy.documents.first
        id = first?.id ?? policy.document.id
        version = first?.version ?? policy.document.version
        source = policy.source
        sha384 = policy.sha384
        fetchedAt = policy.fetchedAt
        layers = policy.documents.isEmpty ? nil : policy.documents
    }
}

/// Builds the effective configuration of a run from loaded files: the levels of
/// the first version (defaults, Global, Project, Run), folded, validated as a
/// whole, frozen.
///
/// The blocking rule: an invalid Global file blocks every run; an invalid Project
/// file blocks that project's runs. Either way the run is refused with the file's diagnostics,
/// and nothing from any file is used. A missing Global file is not an error: the defaults
/// apply. Agent files are not read in the first version, so level 3 is never fed,
/// and level 5 (`agents.<id>.run`) is refused in validation.
public struct RunConfigResolver: Sendable {
    /// What a resolution gives.
    public struct Resolved: Sendable, Equatable {
        /// The builder's output: the frozen configuration, warnings and fold notes.
        public let output: EffectiveConfigBuilder.Output
        /// The Project file used, or `nil` for a resolution without a project.
        public let project: LoadedFile?
        /// The policy the run started with, kept whole so that a later change
        /// to the living run is checked against it; `nil` when there was none.
        public let policy: ActivePolicy?

        /// The id, version, source and SHA-384 of `policy`, or `nil` without one.
        public var policyStamp: PolicyStamp? { policy.map(PolicyStamp.init) }

        init(
            output: EffectiveConfigBuilder.Output, project: LoadedFile?, policy: ActivePolicy? = nil
        ) {
            self.output = output
            self.project = project
            self.policy = policy
        }

        /// The frozen effective configuration.
        public var config: EffectiveConfig { output.config }
    }

    /// The Mac's physical memory in bytes, for the defaults level.
    public let physicalMemory: UInt64

    /// A resolver for a Mac with `physicalMemory` bytes.
    public init(physicalMemory: UInt64) {
        self.physicalMemory = physicalMemory
    }

    /// A resolver with the loader's physical memory.
    public init(loader: ConfigLoader) {
        self.init(physicalMemory: loader.physicalMemory)
    }

    /// The builder whose whole validation is `validateWhole(_:)`.
    public static let builder = EffectiveConfigBuilder(validateWhole: validateWhole)

    /// The effective configuration for a run in `projectFolder`, or for no project when `nil`.
    ///
    /// - Parameters:
    ///   - snapshot: the loaded files.
    ///   - projectFolder: the folder the run is for; its project is found by `ProjectLookup`.
    ///   - runOverrides: level 6, shaped like the effective tree (`{run: {...}}`), with marks
    ///     naming where each value was given (a flag, the New Run sheet).
    ///   - held: values above the Project file and below `runOverrides`, shaped like them. A
    ///     run that comes back after a restart keeps its stricter values here, since the
    ///     Run level may not set every key.
    ///   - agentRuleIDs: the ids of the agent definition's own rules, which
    ///     `run.network.disable` cannot drop.
    /// - Throws: `configInvalid` with the diagnostics of the invalid Global or Project file, or
    ///   of the whole validation; `notFound` when no project records `projectFolder`.
    public func resolve(
        _ snapshot: ConfigSnapshot,
        projectFolder: String?,
        runOverrides: ConfigNode? = nil,
        held: ConfigNode? = nil,
        agentRuleIDs: Set<String> = [],
        starting: Bool = true
    ) throws(AviaryError) -> Resolved {
        if case .invalid(let path, let diagnostics, _) = snapshot.policy {
            // A policy that exists and is not valid stops every new run.
            throw AviaryError.configInvalid(
                diagnostics,
                message: "The policy file \(path) is not valid, so no run can start. "
                    + Self.count(diagnostics))
        }
        if case .refused(let path, let message, _) = snapshot.policy {
            throw AviaryError.configInvalid(
                [
                    PolicySource.error(
                        path, message, hint: "sign in again, or change one of the policies")
                ], message: message)
        }
        // `starting` is false only where nothing starts: a value shown, or a run that lives.
        if starting, let refusal = snapshot.startRefusal {
            throw AviaryError.configInvalid(
                [PolicySource.error(refusal.path, refusal.message, hint: refusal.hint)],
                message: refusal.message)
        }
        if snapshot.global.isInvalid {
            throw AviaryError.configInvalid(
                snapshot.global.diagnostics,
                message: "The Global settings file is not valid, so no run can start. "
                    + Self.count(snapshot.global.diagnostics))
        }
        var project: LoadedFile?
        if let projectFolder {
            guard let found = ProjectLookup.find(folder: projectFolder, in: snapshot) else {
                // A Project file whose path could not be read may be this folder's: refuse
                // with its errors rather than run the folder as if it had no project.
                let unknown = snapshot.projects.filter {
                    $0.isInvalid && $0.recordedProjectPath == nil
                }
                if !unknown.isEmpty {
                    throw AviaryError.configInvalid(
                        unknown.flatMap(\.diagnostics),
                        message: "No project is recorded for \(projectFolder), and some Project "
                            + "files cannot be read.")
                }
                throw AviaryError(
                    .notFound, message: "No project is recorded for \(projectFolder).")
            }
            if found.isInvalid {
                throw AviaryError.configInvalid(
                    found.diagnostics,
                    message: "The settings file of project \(found.projectID ?? found.path) is "
                        + "not valid, so its runs cannot start. " + Self.count(found.diagnostics))
            }
            // A Project file whose path could not be read may record this folder, which would
            // make it a closer match than an ancestor project: refuse with its errors rather
            // than run with the ancestor's settings. Only an exact match is safe.
            let unknown = snapshot.projects.filter {
                $0.isInvalid && $0.recordedProjectPath == nil
            }
            if !unknown.isEmpty,
                found.recordedProjectPath
                    != MeaningPaths.normalize(projectFolder, homeDirectory: snapshot.homeDirectory)
            {
                throw AviaryError.configInvalid(
                    unknown.flatMap(\.diagnostics),
                    message: "\(projectFolder) is inside project \(found.projectID ?? found.path), "
                        + "but some Project files cannot be read, and one may be the project of "
                        + "this folder.")
            }
            project = found
        }
        let fold = PrecedenceFold.fold(
            levels(
                global: snapshot.global, project: project, runOverrides: runOverrides, held: held),
            agentRuleIDs: agentRuleIDs, policy: snapshot.policyInForce)
        if let policy = snapshot.policyInForce {
            // The policy is valid with such a preset; only the run that uses it stops.
            let used = PolicyMeaning.used(in: fold.tree, of: policy)
            if let first = used.first {
                throw AviaryError.configInvalid(
                    used,
                    message: "This run would use a value of \(policy.label) that no run can start "
                        + "with. \(first.keyPath): \(first.problem). "
                        + "Set another value in your settings, or change the policy.")
            }
        }
        let output = try Self.builder.build(fold)
        var active: ActivePolicy?
        if case .active(let found) = snapshot.policy { active = found }
        return Resolved(output: output, project: project, policy: active)
    }

    /// The settings without a project, with the policy in force folded in and nothing validated.
    public func settingsTree(_ snapshot: ConfigSnapshot) -> ConfigNode {
        PrecedenceFold.fold(
            levels(global: snapshot.global, project: nil, runOverrides: nil),
            policy: snapshot.policyInForce
        ).tree
    }

    /// The settings the daemon itself starts with, and why no run without a project could start
    /// with them, if so. A policy never stops the daemon: a value of the policy
    /// that no run can start with gives way to the one below it, here only. A settings file that
    /// is not valid still throws.
    public func daemonSettings(_ snapshot: ConfigSnapshot) throws(AviaryError)
        -> (resolved: Resolved, problem: AviaryError?)
    {
        do throws(AviaryError) {
            return (try resolve(snapshot, projectFolder: nil, starting: false), nil)
        } catch {
            guard let policy = snapshot.policyInForce, !snapshot.global.isInvalid else {
                throw error
            }
            let inputs = levels(global: snapshot.global, project: nil, runOverrides: nil)
            let plain = PrecedenceFold.fold(inputs)
            let folded = PrecedenceFold.fold(inputs, policy: policy)
            var tree = folded.tree
            for finding in Self.validateWhole(tree) where finding.filePath == policy.file {
                guard let keys = (try? KeyPath(parsing: finding.keyPath))?.keysOnly else {
                    continue
                }
                tree = Self.replacing(keys[...], in: tree, by: plain.tree.node(at: KeyPath(keys)))
            }
            let output: EffectiveConfigBuilder.Output
            do throws(AviaryError) {
                output = try Self.builder.build(
                    FoldResult(
                        tree: tree, origins: folded.origins,
                        droppedAllowRules: folded.droppedAllowRules,
                        ignoredDisables: folded.ignoredDisables, refused: folded.refused))
            } catch {
                // The settings alone: what is wrong is not only a value of the policy.
                output = try Self.builder.build(plain)
            }
            return (Resolved(output: output, project: nil), error)
        }
    }

    /// `tree` with `node` at `keys`, or without the key when there is no `node`.
    private static func replacing(
        _ keys: ArraySlice<KeyPath.Component>, in tree: ConfigNode, by node: ConfigNode?
    ) -> ConfigNode {
        guard case .key(let key)? = keys.first, var entries = tree.entries,
            let index = entries.firstIndex(where: { $0.key == key })
        else { return tree }
        let old = entries[index]
        if keys.count > 1 {
            entries[index] = ConfigNode.Entry(
                key: key, keyMark: old.keyMark,
                value: replacing(keys.dropFirst(), in: old.value, by: node))
        } else if let node {
            entries[index] = ConfigNode.Entry(key: key, keyMark: node.mark, value: node)
        } else {
            entries.remove(at: index)
        }
        return ConfigNode(.mapping(entries), mark: tree.mark)
    }

    /// The level inputs of the first version, in fold order. Only valid files feed a level.
    public func levels(
        global: LoadedFile?, project: LoadedFile?, runOverrides: ConfigNode?,
        held: ConfigNode? = nil
    ) -> [LevelInput] {
        var out = [
            LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: physicalMemory))
        ]
        if let document = global?.document {
            out += LevelInput.levels(fromDocument: document.root, kind: .global, agentID: nil)
        }
        if let document = project?.document {
            // agentID nil: level 5 is dropped in the first version.
            out += LevelInput.levels(fromDocument: document.root, kind: .project, agentID: nil)
        }
        if let held { out.append(LevelInput(level: .projectAgent, tree: held)) }
        if let runOverrides {
            out.append(LevelInput(level: .run, tree: runOverrides))
        }
        return out
    }

    // MARK: Whole validation

    /// The validation, "the result is validated as a whole", over an
    /// effective tree: every value against the schema of its section, without the per-level
    /// key rules (the fold applies those), and the first version's scope gate. Findings point
    /// at the file each value came from.
    // Spec is silent on what "validated as a whole" checks beyond the schema. Each file already
    // passed all three passes; what is new in the whole is the Run level, so the whole gets the
    // schema and the scope gate. The same-file meaning checks are not run on it: across levels
    // a meaningless key is shown as not applicable, not an error.
    @Sendable public static func validateWhole(_ tree: ConfigNode) -> [Diagnostic] {
        var context = SchemaCheckContext(kind: .baseImage)  // no level: every key may appear
        var globalPart: [ConfigNode.Entry] = []
        var imagePart: [ConfigNode.Entry] = []
        if let entries = context.mapping(tree, KeyPath(), nil) {
            for entry in entries {
                let path = KeyPath(keys: entry.key)
                switch entry.key {
                case "access": SchemaChecks.checkGlobalAccess(&context, entry.value, path, nil)
                case "advanced": SchemaChecks.checkGlobalAdvanced(&context, entry.value, path, nil)
                case "agents": SchemaChecks.checkGlobalAgents(&context, entry.value, path, nil)
                case "app": SchemaChecks.checkGlobalApp(&context, entry.value, path, nil)
                case "features": SchemaChecks.checkGlobalFeatures(&context, entry.value, path, nil)
                case "desktop": SchemaChecks.checkGlobalDesktop(&context, entry.value, path, nil)
                case "log": SchemaChecks.checkGlobalLog(&context, entry.value, path, nil)
                case "images": SchemaChecks.checkGlobalImages(&context, entry.value, path, nil)
                case "integrations":
                    SchemaChecks.checkGlobalIntegrations(&context, entry.value, path, nil)
                case "mcp": SchemaChecks.checkDefsMcp(&context, entry.value, path, nil)
                case "run": SchemaChecks.checkDefsRun(&context, entry.value, path, nil)
                case "security": SchemaChecks.checkGlobalSecurity(&context, entry.value, path, nil)
                case "server": SchemaChecks.checkGlobalServer(&context, entry.value, path, nil)
                case "storage": SchemaChecks.checkGlobalStorage(&context, entry.value, path, nil)
                case "vm": SchemaChecks.checkGlobalVm(&context, entry.value, path, nil)
                case "image": SchemaChecks.checkDefsImage(&context, entry.value, path, nil)
                default:
                    context.unknownKey(entry, path, known: wholeSections)
                }
                if entry.key == "image" {
                    imagePart.append(entry)
                } else {
                    globalPart.append(entry)
                }
            }
        }
        let schemaFindings = context.diagnostics
        if !schemaFindings.isEmpty {
            return ConfigLoader.inFileOrder(schemaFindings)
        }
        // The Run level's further folders replace the Project's, so the list in
        // the whole may come from the Run level, which no file pass saw: check it here.
        let volumesPath = KeyPath(keys: "run", "filesystem", "volumes")
        if let volumes = tree.node(at: volumesPath) {
            let findings = VolumeChecks.checkList(volumesPath, volumes)
            if !findings.isEmpty {
                return ConfigLoader.inFileOrder(findings)
            }
        }
        // The ports and the blocked countries of the Run level replace the lower levels' lists,
        // and blocked addresses add up over the levels: check the lists
        // of the whole. The union of blocked addresses is held to the same limit as one list.
        var listFindings: [Diagnostic] = []
        let portsPath = KeyPath(keys: "run", "ports")
        if let ports = tree.node(at: portsPath) {
            listFindings += PortChecks.checkList(portsPath, ports)
        }
        // The MCP allowlist of the Run level replaces the Project's.
        let mcpPath = KeyPath(keys: "run", "agent", "mcp", "allow")
        if let mcp = tree.node(at: mcpPath) {
            listFindings += McpChecks.checkList(mcpPath, mcp)
        }
        let addressesPath = KeyPath(keys: "run", "network", "blockAddresses")
        if let addresses = tree.node(at: addressesPath) {
            listFindings += FirewallChecks.checkAddresses(addressesPath, addresses)
        }
        let countriesPath = KeyPath(keys: "run", "network", "blockCountries")
        if let countries = tree.node(at: countriesPath) {
            listFindings += FirewallChecks.checkCountries(countriesPath, countries)
        }
        // The MCP servers of the Global and the Project level add up: check the
        // count of the whole.
        if let servers = tree.node(at: McpChecks.servers) {
            listFindings += McpChecks.checkServers(McpChecks.servers, servers)
        }
        if !listFindings.isEmpty {
            return ConfigLoader.inFileOrder(listFindings)
        }
        let gate =
            VersionGate.check(gateRoot(kind: .global, entries: globalPart, mark: tree.mark))
            + VersionGate.check(gateRoot(kind: .project, entries: imagePart, mark: tree.mark))
        return ConfigLoader.inFileOrder(gate)
    }

    /// The top-level keys an effective tree may hold: the Global sections and `image`.
    static let wholeSections = [
        "access", "advanced", "agents", "app", "desktop", "features", "image", "images",
        "integrations", "log", "mcp", "run", "security", "server", "storage", "vm",
    ]

    /// A root the scope gate reads as a file of `kind` holding `entries`.
    private static func gateRoot(kind: ConfigKind, entries: [ConfigNode.Entry], mark: SourceMark)
        -> ConfigNode
    {
        let kindEntry = ConfigNode.Entry(
            key: "kind", keyMark: mark, value: ConfigNode(.string(kind.rawValue), mark: mark))
        return ConfigNode(.mapping([kindEntry] + entries), mark: mark)
    }

    private static func count(_ diagnostics: [Diagnostic]) -> String {
        let errors = diagnostics.filter { $0.severity == .error }.count
        return errors == 1 ? "1 error." : "\(errors) errors."
    }
}
