import ArgumentParser
import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

/// The agents the command line knows, read from the agent definition files (`agents/<id>.json`,
/// the files `AgentDefinition` decodes and the daemon reads). Adding an agent is adding a
/// definition file; nothing in the command line changes.
struct AgentCatalog: Sendable, Equatable {
    /// The agent `aviary run` uses when no `--agent` is given: the first of the bundled
    /// definitions, Claude Code.
    static let defaultAgent = V1Defaults.bundledAgentIDs[0]
    /// Used only when no definitions folder can be found (a build run from the source tree):
    /// the ids of the definitions the app bundles, so a missing folder still
    /// gives every bundled agent.
    static let fallbackIDs = V1Defaults.bundledAgentIDs

    /// The words a first argument can already mean. An agent with one of these ids is ignored,
    /// so an agent can never shadow a command.
    static let reserved: Set<String> = Set(
        AviaryCommand.configuration.subcommands.compactMap { $0.configuration.commandName }
            + ["help"])

    /// The ids, sorted, each valid and not reserved.
    let ids: [String]

    func contains(_ id: String) -> Bool { ids.contains(id) }

    /// The catalog of the definitions in `folder`. A file counts when it decodes as an agent
    /// definition whose id is the file's name. When `folder` is nil, missing or holds no usable
    /// definition, the fallback applies.
    static func load(folder: String?) -> AgentCatalog {
        var found = Set<String>()
        if let folder,
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder)
        {
            for name in names where name.hasSuffix(".json") {
                let id = String(name.dropLast(".json".count))
                guard isValid(id), !reserved.contains(id),
                    let definition = try? AgentDefinition.load(
                        contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name)),
                    definition.id == id
                else { continue }
                found.insert(id)
            }
        }
        if found.isEmpty { found = Set(fallbackIDs) }
        return AgentCatalog(ids: found.sorted())
    }

    static func load(_ context: CLIContext) -> AgentCatalog {
        load(folder: context.agentsFolder)
    }

    /// The ids to list to a person: the catalog without the agents whose effective
    /// `agents.<id>.enabled` is false, from the Global file and the policy. A
    /// configuration that cannot be read hides nothing. `rewrite` keeps the whole catalog, so a
    /// run of a hidden agent is refused by the daemon with its plain message.
    static func listed(_ context: CLIContext) -> [String] {
        let all = load(context).ids
        let session = ConfigSession(
            context: context, root: ConfigRoot(homeDirectory: context.homeDirectory))
        let loader = session.loader
        guard
            let tree = try? RunConfigResolver(loader: loader)
                .resolve(loader.load(), projectFolder: nil).config.tree
        else { return all }
        return all.filter { tree["agents"]?[$0]?["enabled"]?.bool != false }
    }

    /// The warnings: a model or effort level the policy allows and no agent
    /// definition of this catalog offers.
    static func offerWarnings(_ policy: PolicyDocument, context: CLIContext) -> [Diagnostic] {
        var models: [String] = []
        var levels: [String] = []
        if let folder = context.agentsFolder,
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder)
        {
            for name in names where name.hasSuffix(".json") {
                guard
                    let found = try? AgentDefinition.load(
                        contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name))
                else { continue }
                models += found.modelOptions.models
                levels += found.modelOptions.effortLevels
            }
        }
        // With no definitions folder there is nothing to compare with: no warning.
        guard !models.isEmpty || !levels.isEmpty else { return [] }
        return policy.offerWarnings(models: models, levels: levels)
    }

    /// `[a-z0-9][a-z0-9-]*`, the form of an agent id in `BaseImageResources.agentDefinition`.
    static func isValid(_ id: String) -> Bool {
        id.wholeMatch(of: #/[a-z0-9][a-z0-9-]*/#) != nil
    }

    /// The definitions folder of this process: the one the app bundle ships, found from the
    /// executable. `AVIARY_AGENTS_FOLDER` names another, for a build outside the bundle.
    static func liveFolder(environment: [String: String]) -> String? {
        if let named = environment["AVIARY_AGENTS_FOLDER"], !named.isEmpty { return named }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            return nil
        }
        let candidates = [
            executable.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/agents"),
            executable.deletingLastPathComponent().appendingPathComponent("Resources/agents"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }?.path
    }
}

/// `aviary <agent> <command> ...`: the agent's name first. It is rewritten to the form the
/// parser knows, `aviary <command> --agent <agent> ...`, so both forms reach the same code.
enum AgentForm {
    /// The commands an agent word may be followed by. Each one takes `--agent`.
    static let commands: [String] = ["run"]

    enum Outcome: Equatable {
        /// Not the agent form: parse the arguments as they are.
        case unchanged
        case rewritten([String])
        /// The words for standard error; the status is usage.
        case refused(String)
    }

    static func rewrite(_ arguments: [String], catalog: AgentCatalog) -> Outcome {
        guard let first = arguments.first, !first.hasPrefix("-"),
            !AgentCatalog.reserved.contains(first)
        else { return .unchanged }
        let known = catalog.ids.joined(separator: ", ")
        guard catalog.contains(first) else {
            return .refused(
                "unknown command or agent \(shown(first)). Agents: \(known). "
                    + "Commands: \(AgentCatalog.reserved.sorted().joined(separator: ", ")).")
        }
        guard arguments.count >= 2, !arguments[1].hasPrefix("-") else {
            return .refused(
                "\(first) needs a command: aviary \(first) \(commands.joined(separator: " | ")).")
        }
        let command = arguments[1]
        guard commands.contains(command) else {
            return .refused(
                "\(first) has no command \(shown(command)). Commands: "
                    + "\(commands.joined(separator: ", ")).")
        }
        let rest = Array(arguments.dropFirst(2))
        // Only words before `--` or `--prompt` are the command's own; after them they are the
        // agent's.
        let own = rest.prefix { $0 != "--" && $0 != "--prompt" }
        if own.contains(where: {
            $0 == "--agent" || $0.hasPrefix("--agent=") || namesShortAgent($0)
        }) {
            return .refused(
                "the agent is already named: \(first). Remove --agent, or use aviary \(command) "
                    + "--agent <id>.")
        }
        return .rewritten([command, "--agent", first] + rest)
    }

    /// True when `word` is `-a`, alone or in a group of short flags such as `-ia`.
    private static func namesShortAgent(_ word: String) -> Bool {
        word.hasPrefix("-") && !word.hasPrefix("--") && word.dropFirst().contains("a")
    }

    private static func shown(_ text: String) -> String {
        "\"" + SafeText.clean(text, keepNewlines: false) + "\""
    }
}
