import AviaryKit
import Foundation

/// Builds the effective configuration of a run (spec 13.3) from loaded files: the levels of
/// the first version (defaults, Global, Project, Run; amendment B13), folded, validated as a
/// whole, frozen.
///
/// The blocking rule of spec 13.7: an invalid Global file blocks every run; an invalid Project
/// file blocks that project's runs. Either way the run is refused with the file's diagnostics,
/// and nothing from any file is used. A missing Global file is not an error: the defaults
/// apply. Agent files are not read in the first version (ADR 0006), so level 3 is never fed,
/// and level 5 (`agents.<id>.run`) is refused in validation (B13).
public struct RunConfigResolver: Sendable {
    /// What a resolution gives.
    public struct Resolved: Sendable, Equatable {
        /// The builder's output: the frozen configuration, warnings and fold notes.
        public let output: EffectiveConfigBuilder.Output
        /// The Project file used, or `nil` for a resolution without a project.
        public let project: LoadedFile?

        /// The frozen effective configuration.
        public var config: EffectiveConfig { output.config }
    }

    /// The Mac's physical memory in bytes, for the defaults level (amendment B7).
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
    ///   - agentRuleIDs: the ids of the agent definition's own rules, which
    ///     `run.network.disable` cannot drop.
    /// - Throws: `configInvalid` with the diagnostics of the invalid Global or Project file, or
    ///   of the whole validation; `notFound` when no project records `projectFolder`.
    public func resolve(
        _ snapshot: ConfigSnapshot,
        projectFolder: String?,
        runOverrides: ConfigNode? = nil,
        agentRuleIDs: Set<String> = []
    ) throws(AviaryError) -> Resolved {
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
            // than run with the ancestor's settings (spec 13.7). Only an exact match is safe.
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
        let output = try Self.builder.build(
            levels(global: snapshot.global, project: project, runOverrides: runOverrides),
            agentRuleIDs: agentRuleIDs)
        return Resolved(output: output, project: project)
    }

    /// The level inputs of the first version, in fold order. Only valid files feed a level.
    public func levels(
        global: LoadedFile?, project: LoadedFile?, runOverrides: ConfigNode?
    ) -> [LevelInput] {
        var out = [
            LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: physicalMemory))
        ]
        if let document = global?.document {
            out += LevelInput.levels(fromDocument: document.root, kind: .global, agentID: nil)
        }
        if let document = project?.document {
            // agentID nil: level 5 is dropped in the first version (amendment B13).
            out += LevelInput.levels(fromDocument: document.root, kind: .project, agentID: nil)
        }
        if let runOverrides {
            out.append(LevelInput(level: .run, tree: runOverrides))
        }
        return out
    }

    // MARK: Whole validation

    /// The validation of spec 13.3, "the result is validated as a whole (13.7)", over an
    /// effective tree: every value against the schema of its section, without the per-level
    /// key rules (the fold applies those), and the first version's scope gate. Findings point
    /// at the file each value came from.
    // Spec is silent on what "validated as a whole" checks beyond the schema. Each file already
    // passed all three passes; what is new in the whole is the Run level, so the whole gets the
    // schema and the scope gate. The same-file meaning checks are not run on it: across levels
    // a meaningless key is shown as not applicable, not an error (spec 13.3, CF-7).
    @Sendable public static func validateWhole(_ tree: ConfigNode) -> [Diagnostic] {
        var context = SchemaCheckContext(kind: .baseImage)  // no level: every key may appear
        var globalPart: [ConfigNode.Entry] = []
        var imagePart: [ConfigNode.Entry] = []
        if let entries = context.mapping(tree, KeyPath(), nil) {
            for entry in entries {
                let path = KeyPath(keys: entry.key)
                switch entry.key {
                case "advanced": SchemaChecks.checkGlobalAdvanced(&context, entry.value, path, nil)
                case "agents": SchemaChecks.checkGlobalAgents(&context, entry.value, path, nil)
                case "app": SchemaChecks.checkGlobalApp(&context, entry.value, path, nil)
                case "auto": SchemaChecks.checkDefsAuto(&context, entry.value, path, nil)
                case "images": SchemaChecks.checkGlobalImages(&context, entry.value, path, nil)
                case "integrations":
                    SchemaChecks.checkGlobalIntegrations(&context, entry.value, path, nil)
                case "mcp": SchemaChecks.checkDefsMcp(&context, entry.value, path, nil)
                case "run": SchemaChecks.checkDefsRun(&context, entry.value, path, nil)
                case "security": SchemaChecks.checkGlobalSecurity(&context, entry.value, path, nil)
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
        // The Run level's further folders replace the Project's (amendment C38), so the list in
        // the whole may come from the Run level, which no file pass saw: check it here.
        let volumesPath = KeyPath(keys: "run", "filesystem", "volumes")
        if let volumes = tree.node(at: volumesPath) {
            let findings = VolumeChecks.checkList(volumesPath, volumes)
            if !findings.isEmpty {
                return ConfigLoader.inFileOrder(findings)
            }
        }
        // The ports and the blocked countries of the Run level replace the lower levels' lists,
        // and blocked addresses add up over the levels (amendments C41, C42): check the lists
        // of the whole. The union of blocked addresses is held to the same limit as one list.
        var listFindings: [Diagnostic] = []
        let portsPath = KeyPath(keys: "run", "ports")
        if let ports = tree.node(at: portsPath) {
            listFindings += PortChecks.checkList(portsPath, ports)
        }
        // The MCP allowlist of the Run level replaces the Project's (amendment C46).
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
        // The context marks may come from different levels (amendment C45): check the size
        // and the order of the marks on the effective values.
        if let run = tree.node(at: KeyPath(keys: "run")) {
            listFindings += ContextChecks.checkRun(KeyPath(keys: "run"), run)
        }
        // The MCP servers of the Global and the Project level add up (amendment C71): check the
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
        "advanced", "agents", "app", "auto", "image", "images", "integrations", "mcp", "run",
        "security", "storage", "vm",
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
