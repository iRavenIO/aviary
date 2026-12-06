import ArgumentParser
import AviaryKit
import Foundation
import Synchronization

/// `aviary run` (spec 3.3 and 14.2, ruling E78): start a run. By default it goes on in the
/// background and the command prints its id; `-i` attaches the terminal. What the shims call.
///
/// Flags the first version does not support are parsed and refused with exit 64 (ruling R2).
struct RunCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Start a run in the background; with -i, attach the terminal.",
        discussion: """
            By default the run goes on in the background: the command prints the run id and \
            `aviary attach <id>`, then exits 0. Use -i to attach the terminal as the run starts.
            --prompt must be the last flag. It takes all the words after it, joins them with \
            spaces and gives them to the agent as its last argument. It cannot be used with \
            agent arguments after `--`.
            """)

    // Spec is silent: a terminal the daemon cut while the run goes on exits 74 (EX_IOERR), apart
    // from 75, a daemon that is gone.
    static let disconnectedStatus: Int32 = 74

    /// The sentence of ruling R2.
    static let notInThisVersion = "not in this version of Aviary"

    // Ruling L3: the often used options have a short name. `-p` is kept for `--port` (wave
    // 13), so `--prompt` has none.
    @Option(
        name: [.customShort("a"), .long],
        help: ArgumentHelp(
            "The agent to run, by its id. `aviary <agent> run` names it "
                + "first.",
            valueName: "id"),
        completion: .agentIds)
    var agent: String = AgentCatalog.defaultAgent
    @Option(
        name: [.customShort("P"), .long],
        help: ArgumentHelp(
            "The security profile: strict, open-network, direct or full-access. Default: from "
                + "the configuration files.",
            valueName: "name"))
    var profile: String?
    @Option(
        name: .long,
        help: ArgumentHelp(
            "The file system mode: isolated or direct. Only isolated in this version. Default: "
                + "from the configuration files.",
            valueName: "mode"))
    var fs: String?
    @Option(
        name: .long,
        help: ArgumentHelp(
            "The user the agent runs as in the VM. Not in this version.", valueName: "user"))
    var user: String?
    @Option(
        name: [.customShort("n"), .long],
        help: ArgumentHelp(
            "The network mode: allowlist, open or blocked. Default: from the configuration "
                + "files.",
            valueName: "mode"))
    var net: String?
    @Option(
        name: [.customShort("A"), .long],
        help: ArgumentHelp(
            "A host the run may reach, as host or host:port. Repeat it for more hosts. Default: "
                + "the hosts of the configuration files.",
            valueName: "host"))
    var allow: [String] = []
    // Wave 13 rulings M2 to M7: the firewall and the bypass list for this run.
    @Option(
        name: [.customShort("D"), .long],
        help: ArgumentHelp(
            "A blocked domain, as a host pattern such as example.com or *.example.com. Repeat it "
                + "for more. It is added to the blocked domains of the configuration files. A "
                + "domain rule does not stop a request to the address itself; use --block for "
                + "that. Default: the blocked domains of the configuration files.",
            valueName: "host-pattern"))
    var deny: [String] = []
    @Option(
        name: [.customShort("b"), .long],
        help: ArgumentHelp(
            "A blocked IPv4 or IPv6 address or CIDR range, such as 203.0.113.7 or "
                + "2001:db8::/32. Repeat it for more, at most "
                + "\(ProjectSettingLimits.maxBlockAddresses). It is added to the blocked "
                + "addresses of the configuration files. It only blocks; it never opens a "
                + "private address. Default: the blocked addresses of the configuration files.",
            valueName: "address"))
    var block: [String] = []
    @Option(
        name: [.customShort("C"), .customLong("block-country")],
        help: ArgumentHelp(
            "A blocked country, as an ISO 3166 two-letter code such as KP. Repeat it for more. "
                + "Given once or more, it replaces the configured list for this run. "
                + "\(Self.noCountry) alone blocks no country for this run. The country is that "
                + "of the server that answered, from a table updated monthly. Default: the "
                + "configured list, else KP.",
            valueName: "code"))
    var blockCountries: [String] = []
    @Option(
        name: [.customShort("B"), .long],
        help: ArgumentHelp(
            "A host whose TLS the proxy does not open, as a host pattern. Port 443 only. Only "
                + "metadata is recorded (name, address, bytes, time) and nothing is injected. "
                + "--deny and the firewall win over it. Repeat it for more. It is added to the "
                + "bypass hosts of the configuration files. Default: the bypass hosts of the "
                + "configuration files.",
            valueName: "host-pattern"))
    var bypass: [String] = []
    @Option(
        name: .long,
        help: ArgumentHelp(
            "How changes reach the Mac: manual or automatic. Only manual in this version. "
                + "Default: manual.",
            valueName: "mode"))
    var apply: String?
    @Option(
        name: [.customShort("V"), .long],
        help: ArgumentHelp(
            "The VM profile, by name, such as small, standard or large. Default: from the "
                + "configuration files.",
            valueName: "name"))
    var vm: String?
    @Option(
        name: [.customShort("c"), .long],
        help: ArgumentHelp(
            "The number of CPUs of the VM, a whole number from 1 to \(Self.maxCpus). It "
                + "overrides the VM profile. Default: the VM profile's number.",
            valueName: "count"))
    var cpus: String?
    @Option(
        name: [.customShort("m"), .long],
        help: ArgumentHelp(
            "The memory of the VM, a whole number and MB or GB, such as 8GB or \"512 MB\". It "
                + "overrides the VM profile. Default: the VM profile's memory.",
            valueName: "size"))
    var memory: String?
    @Option(
        name: [.customShort("v"), .customLong("volume")],
        help: ArgumentHelp(
            "A further Mac folder to show in the VM at the same path, read-only. A relative "
                + "path starts at the current folder; ~ is your home folder. Repeat it for more "
                + "folders, at most \(ProjectSettingLimits.maxVolumes). Given once or more, it "
                + "replaces the project's list for this run. Default: the folders of the "
                + "configuration files.",
            valueName: "path"))
    var volumes: [String] = []
    // Wave 13 ruling M1.
    @Option(
        name: [.customShort("p"), .customLong("port")],
        help: ArgumentHelp(
            "Forward a TCP port of the VM to localhost of the Mac (127.0.0.1 and ::1 only), as "
                + "guestPort or macPort:guestPort, such as 3000 or 8080:3000. A bare guestPort "
                + "uses the same Mac port. The Mac port must be 1024 or above. Repeat it for "
                + "more, at most \(ProjectSettingLimits.maxPorts). Given once or more, it "
                + "replaces the project's list for this run. Nothing of a forwarded connection "
                + "is recorded or inspected, and every process on the Mac can reach the port. "
                + "Default: the ports of the configuration files.",
            valueName: "[macPort:]guestPort"))
    var ports: [String] = []
    @Option(
        name: [.customShort("M"), .long],
        help: ArgumentHelp(
            "The agent's model, for this run only: no file is changed. Letters, digits and "
                + ". - _ [ ], at most 64 characters, or auto: Aviary picks one of the agent's "
                + "models on this Mac at the start. Default: from the configuration files, else "
                + "the agent's own.",
            valueName: "name"))
    var model: String?
    @Option(
        name: [.customShort("e"), .long],
        help: ArgumentHelp(
            "The agent's effort level, for this run only: no file is changed. One of the "
                + "agent's levels, such as low, medium or high. Default: from the configuration "
                + "files, else the agent's own.",
            valueName: "level"))
    var effort: String?
    // Amendment C45: no short form, as `-C` is `--block-country`.
    @Option(
        name: .customLong("context-size"),
        help: ArgumentHelp(
            "The size at which the agent compacts its context, for this run only: auto, or a "
                + "whole number of tokens from \(Self.contextSizes.lowerBound) to "
                + "\(Self.contextSizes.upperBound). The agent may allow a narrower range. "
                + "Default: from the configuration files, else auto.",
            valueName: "auto|tokens"))
    var contextSize: String?
    // Amendment C46: no short form.
    @Option(
        name: .customLong("mcp-allow"),
        help: ArgumentHelp(
            "An MCP server of the project's .mcp.json that the agent may load, for this run "
                + "only. Repeat it for more, at most \(ProjectSettingLimits.maxMcpServers). A "
                + "name is 1 to \(ProjectSettingLimits.maxMcpNameBytes) letters, digits, - and "
                + "_. Given once or more, it replaces the configured list for this run, and the "
                + "agent loads no other MCP server. \(Self.noMcpServer) alone loads no MCP "
                + "server. Default: the configured run.agent.mcp.allow, else the agent loads "
                + "what it has.",
            valueName: "name"))
    var mcpAllow: [String] = []
    @Option(
        name: .customLong("sign-in"),
        help: ArgumentHelp(
            "The way to sign in for this run. See `aviary sign-in`.", valueName: "way"))
    var signIn: String?
    @Option(
        name: .long,
        help: ArgumentHelp(
            "The image version to use. Not in this version.", valueName: "version"))
    var image: String?
    // Premium plan E, 1.13: the tag is checked by the one tag rule before any call.
    @Option(
        name: .customLong("image-tag"),
        help: ArgumentHelp(
            "Start from the newest golden image with this tag for the project and agent. The "
                + "run fails when none has it. See `aviary image golden`. Default: the golden "
                + "image chosen for the project, else the newest, else the project image.",
            valueName: "tag"),
        completion: .imageTags)
    var imageTag: String?
    @Flag(
        name: .long,
        help: ArgumentHelp(
            "Wait while the image is built, instead of failing. Default: off, so a missing "
                + "image fails the start."))
    var waitImage = false
    @Flag(name: .long, help: "Do not print the banner. Default: the banner is printed.")
    var noBanner = false
    @Flag(
        name: .long,
        help: ArgumentHelp(
            "Do not restore the agent's saved state, and do not save it when the run ends. "
                + "Default: the state is restored and saved."))
    var noSavedState = false
    @Flag(
        name: [.customShort("i"), .long],
        help: ArgumentHelp(
            "Attach this terminal as the run starts. Default: at a terminal the run goes on "
                + "in the background; from a script or a pipe it is attached."))
    var interactive = false
    @Flag(name: .long, help: PasteImport.optionHelp)
    var noPasteFiles = false
    @Argument(
        parsing: .postTerminator,
        help: ArgumentHelp(
            "The agent's own arguments, after `--`. Default: none.", valueName: "agent-arguments"
        ))
    var arguments: [String] = []
    @Option(
        name: .long, parsing: .remaining,
        help: ArgumentHelp(
            "The first prompt. Must be the last option; takes all the words after it. It has no "
                + "short name. Default: none.",
            valueName: "words"))
    var prompt: [String] = []

    /// The most CPUs a start request may ask for; the daemon refuses more.
    static let maxCpus = 256

    /// The word that, given alone to `--block-country`, sends an empty list: no country is
    /// blocked for this run, so the default KP is lifted (ruling M4). An empty word would be
    /// easy to lose in a shell, so a plain word is used.
    static let noCountry = "none"

    /// The `--block-country` list as the request carries it: nil when the option is not given,
    /// empty for `none` alone, else the codes as given (the daemon checks them).
    var countryList: [String]? {
        if blockCountries.isEmpty { return nil }
        return blockCountries == [Self.noCountry] ? [] : blockCountries
    }

    /// The word that, given alone to `--mcp-allow`, sends an empty list: the agent loads no MCP
    /// server (amendment C46, ruling S2). The same word as `--block-country none`.
    static let noMcpServer = "none"

    /// The `--mcp-allow` list as the request carries it: nil when the option is not given,
    /// empty for `none` alone, else the names as given.
    var mcpAllowList: [String]? {
        if mcpAllow.isEmpty { return nil }
        return mcpAllow == [Self.noMcpServer] ? [] : mcpAllow
    }

    /// The arguments the agent gets: those after `--`, or the prompt as one last argument.
    /// The guest's limits apply to all of them. The request carries the prompt as its own
    /// field (amendment C69), so `arguments` alone go as the agent's arguments.
    var agentArguments: [String] {
        promptText.map { arguments + [$0] } ?? arguments
    }

    /// The words of `--prompt` as one text, or nil without `--prompt`.
    var promptText: String? {
        prompt.isEmpty ? nil : prompt.joined(separator: " ")
    }

    /// Why the flags are refused, or `nil` when they are accepted. The text is final.
    /// `agentModels` is the `models` list of the agent's definition, nil when it is not known.
    func refusal(known: [String] = AgentCatalog.fallbackIDs, agentModels: [String]? = nil)
        -> String?
    {
        if !known.contains(agent) {
            return "--agent \(shown(agent)) is \(Self.notInThisVersion); use --agent "
                + known.joined(separator: " or --agent ")
        }
        // Amendment C69: Auto picks among the definition's models, so it needs at least one.
        if model == StartRunRequest.autoModel, let agentModels, agentModels.isEmpty {
            return "--model auto is not available for \(agent): its definition lists no models "
                + "to choose from. Name a model, or leave --model out."
        }
        if !prompt.isEmpty {
            if !arguments.isEmpty {
                return "--prompt cannot be used with agent arguments after --"
            }
            if prompt.joined(separator: " ").allSatisfy(\.isWhitespace) {
                return "--prompt needs at least one word"
            }
            let text = prompt.joined(separator: " ")
            // L1: the agent would read a leading dash as one of its own options.
            if text.hasPrefix("-") {
                return "--prompt cannot start with a dash; the agent would read it as an option"
            }
        }
        // M5: the guest takes at most 1,024 bytes an argument and no control characters except
        // tab and line breaks. Refused here, before a VM boots.
        if agentArguments.count > GuestLimits.clientArguments {
            return "too many agent arguments (the most is \(GuestLimits.clientArguments))"
        }
        for argument in agentArguments where !GuestLimits.acceptsArgument(argument) {
            let what = prompt.isEmpty ? "an agent argument" : "the prompt"
            if argument.utf8.count > GuestLimits.argumentBytes {
                return "\(what) is \(argument.utf8.count) bytes long; the most is "
                    + "\(GuestLimits.argumentBytes)"
            }
            return "\(what) holds a control character; only tab and line breaks are allowed"
        }
        if let fs {
            if fs == "direct" { return "--fs direct is \(Self.notInThisVersion)" }
            if fs != "isolated" { return "--fs must be isolated or direct, not \(shown(fs))" }
        }
        if user != nil { return "--user is \(Self.notInThisVersion)" }
        if let apply {
            if apply == "automatic" { return "--apply automatic is \(Self.notInThisVersion)" }
            if apply != "manual" {
                return "--apply must be manual or automatic, not \(shown(apply))"
            }
        }
        if image != nil { return "--image is \(Self.notInThisVersion)" }
        if let imageTag, CustomImageTag(imageTag) == nil {
            return "--image-tag is not valid, not \(shown(imageTag)). "
                + CustomImageTag.ruleMessage
        }
        if let net, NetworkMode(rawValue: net) == nil {
            return "--net must be allowlist, open or blocked, not \(shown(net))"
        }
        if let cpus, Self.cpuCount(cpus) == nil {
            return "--cpus must be a whole number from 1 to \(Self.maxCpus), not \(shown(cpus))"
        }
        if let memory, !Self.isMemoryForm(memory) {
            return "--memory must be a whole number and MB or GB, such as 8GB or \"512 MB\", not "
                + shown(memory)
        }
        if let model, !Self.isAgentValue(model) {
            return "--model must be letters, digits and . - _ [ ], at most 64 characters, and "
                + "not start with a dash, not \(shown(model))"
        }
        if let effort, !Self.isAgentValue(effort) {
            return "--effort must be letters, digits and . - _ [ ], at most 64 characters, and "
                + "not start with a dash, not \(shown(effort))"
        }
        if let contextSize, !Self.isContextSize(contextSize) {
            return "--context-size must be \(ProjectSettingLimits.contextSizeAuto) or a whole "
                + "number of tokens from \(Self.contextSizes.lowerBound) to "
                + "\(Self.contextSizes.upperBound), not \(shown(contextSize))"
        }
        if let problem = mcpAllowRefusal() { return problem }
        if let signIn, !Self.isSignInForm(signIn) {
            return "--sign-in must be a way id: lowercase letters, digits and hyphens, not "
                + shown(signIn)
        }
        if volumes.count > ProjectSettingLimits.maxVolumes {
            return "--volume can be given at most \(ProjectSettingLimits.maxVolumes) times, not "
                + "\(volumes.count)"
        }
        if ports.count > ProjectSettingLimits.maxPorts {
            return "--port can be given at most \(ProjectSettingLimits.maxPorts) times, not "
                + "\(ports.count)"
        }
        if block.count > ProjectSettingLimits.maxBlockAddresses {
            return "--block can be given at most \(ProjectSettingLimits.maxBlockAddresses) times, "
                + "not \(block.count)"
        }
        if blockCountries.count > 1, blockCountries.contains(Self.noCountry) {
            return "--block-country \(Self.noCountry) must be given alone"
        }
        return nil
    }

    /// Why a `--volume` folder is refused, or `nil` when every one has a usable form. The paths
    /// are made absolute in `context` first; the daemon checks the folders themselves.
    func volumeRefusal(in context: CLIContext) -> String? {
        for (given, path) in zip(volumes, volumePaths(in: context)) {
            if given.isEmpty || !ProjectSettingLimits.isVolumeForm(path) {
                return "--volume \(shown(given)) is not a usable folder path: it must not be "
                    + "empty or /, hold a control character or be longer than "
                    + "\(ProjectSettingLimits.maxPathBytes) bytes"
            }
        }
        return nil
    }

    /// The `--volume` paths made absolute: `~` is the home folder, a relative path starts at the
    /// current folder.
    func volumePaths(in context: CLIContext) -> [String] {
        volumes.map { context.absolutePath($0) }
    }

    /// The number of `--cpus`, or nil when it is not a whole number from 1 to `maxCpus`.
    static func cpuCount(_ text: String) -> Int? {
        guard text.wholeMatch(of: #/[0-9]{1,4}/#) != nil, let count = Int(text),
            (1...maxCpus).contains(count)
        else { return nil }
        return count
    }

    /// The form of a size in the schema (`$defs/size`): `^[1-9][0-9]* ?(MB|GB)$`. Spec is
    /// silent on a longest size; the daemon refuses more than 32 bytes, so the CLI does too.
    static func isMemoryForm(_ text: String) -> Bool {
        text.utf8.count <= 32 && text.wholeMatch(of: #/[1-9][0-9]* ?(MB|GB)/#) != nil
    }

    /// The form of `agent.model` and `agent.effort` in the schema:
    /// `^[A-Za-z0-9._\[\]][A-Za-z0-9._\[\]-]{0,63}$`.
    static func isAgentValue(_ text: String) -> Bool {
        text.wholeMatch(of: #/[A-Za-z0-9._\[\]][A-Za-z0-9._\[\]\-]{0,63}/#) != nil
    }

    /// The token range of `--context-size` (amendment C45).
    static let contextSizes = ProjectSettingLimits.contextSizeRange

    /// The daemon's rule for `run.context.size` (`ContextChecks.sizeProblem`): `auto`, or ASCII
    /// digits without a leading zero whose number lies in `contextSizes`.
    static func isContextSize(_ text: String) -> Bool {
        if text == ProjectSettingLimits.contextSizeAuto { return true }
        guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            !text.hasPrefix("0"), let number = Int(text)
        else { return false }
        return contextSizes.contains(number)
    }

    /// Why `--mcp-allow` is refused, or `nil` (amendment C46). `none` must be given alone; any
    /// other value must be a server name of `ProjectSettingLimits.isMcpServerName`.
    func mcpAllowRefusal() -> String? {
        if mcpAllow.count > 1, mcpAllow.contains(Self.noMcpServer) {
            return "--mcp-allow \(Self.noMcpServer) must be given alone"
        }
        if mcpAllow.count > ProjectSettingLimits.maxMcpServers {
            return "--mcp-allow can be given at most \(ProjectSettingLimits.maxMcpServers) times, "
                + "not \(mcpAllow.count)"
        }
        for name in mcpAllow
        where name != Self.noMcpServer
            && !ProjectSettingLimits.isMcpServerName(name)
        {
            return "--mcp-allow must be an MCP server name of 1 to "
                + "\(ProjectSettingLimits.maxMcpNameBytes) letters, digits, - and _, not "
                + shown(name)
        }
        return nil
    }

    /// How one start request ended.
    enum StartAttempt {
        case started(StartedRun)
        case failed(AviaryError)
        case unknownFailure
    }

    /// Sends the start request once and shows its progress.
    static func start(
        _ request: StartRunRequest, connection: DaemonConnection, context: CLIContext
    ) async -> StartAttempt {
        let announced = Mutex(false)
        // Styled: one spinner line that follows the daemon's steps. Plain: one line per step,
        // as before.
        let waiting = context.style.styled ? Waiting("Starting the run", context: context) : nil
        do {
            let started = try await connection.startRun(request) { progress in
                // M1: the id comes with the first line, so a run whose starter went away can be
                // found and stopped.
                if let id = progress.runId, Self.firstTime(announced) {
                    let shown = SafeText.clean(id, keepNewlines: false)
                    let line =
                        RunText.prefix + "run " + shown + " (stop it with: aviary stop " + shown
                        + ")"
                    if let waiting { waiting.note(line) } else { context.printError(line) }
                }
                let text = SafeText.clean(progress.text, keepNewlines: false)
                if let waiting {
                    waiting.update(text)
                } else {
                    context.printError(RunText.prefix + text)
                }
            }
            waiting?.end()
            return .started(started)
        } catch let error as AviaryError {
            waiting?.end()
            return .failed(error)
        } catch {
            waiting?.end()
            return .unknownFailure
        }
    }

    private func shown(_ text: String) -> String {
        "\"" + SafeText.clean(text, keepNewlines: false) + "\""
    }

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        if let message = refusal(
            known: AgentCatalog.load(context).ids,
            agentModels: RunAgentModels.models(of: agent, folder: context.agentsFolder))
            ?? volumeRefusal(in: context)
        {
            context.printError("aviary: " + message)
            return ExitStatus.usage
        }
        var request = makeRequest(context: context, services: services)
        // H1: without a terminal on stdin and stdout (a pipe, a script) the run is attached, so
        // its output and exit status reach the caller. Only a person at a terminal gets the
        // background default.
        let attached = interactive || !services.atTerminal(services.standard)
        if !attached { RunDetach.apply(to: &request) }

        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return RunExit.unavailable
        }
        defer { connection.close() }

        let started: StartedRun
        var attempt = await Self.start(
            request, connection: connection, context: context)
        // C62: at a terminal only, a start without a sign-in offers one, then tries once more.
        if case .failed(let error) = attempt, error.code == .credentialMissing,
            services.atTerminal(services.standard), let offer = services.offerSignIn
        {
            context.result(.failure, SafeText.block(error.description, indent: "  "))
            if await offer(request.agentId, connection, context) {
                attempt = await Self.start(
                    request, connection: connection, context: context)
            } else {
                return RunExit.status(for: error)
            }
        }
        switch attempt {
        case .started(let made):
            started = made
        case .failed(let error):
            context.result(.failure, SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        case .unknownFailure:
            context.result(.failure, "the run could not start.")
            return ExitStatus.failure
        }

        for warning in started.reply.warnings {
            context.printError(RunText.prefix + SafeText.clean(warning, keepNewlines: false))
        }
        if !noBanner, !started.reply.banner.isEmpty {
            context.printError(SafeText.block(started.reply.banner))
        }
        if !attached {
            // A detached start has no terminal (H2); one that arrives is closed unread.
            try? started.terminal?.close()
            let id = SafeText.clean(started.reply.runId, keepNewlines: false)
            context.print(id)
            context.print("aviary attach \(id)")
            context.print("aviary stop \(id)")
            // An attached run ends with the line of how it ended; a detached start ends here.
            context.result(.success, "Run " + id + " started.", toError: true)
            return 0
        }
        guard let terminal = started.terminal else {
            context.printError(RunText.prefix + "the daemon sent no terminal.")
            return ExitStatus.failure
        }
        let paste =
            PasteImport.isOn(option: noPasteFiles, environment: context.environment)
            ? PasteImport.live(
                connection: connection, runId: started.reply.runId, home: context.homeDirectory,
                projectFolder: request.projectRoot) : nil
        return await Self.attach(
            terminal, runId: started.reply.runId, filterOn: Self.filterOn(started.reply),
            connection: connection, context: context, services: services, pasteImport: paste)
    }

    /// True the first time it is called with `flag`.
    private static func firstTime(_ flag: borrowing Mutex<Bool>) -> Bool {
        flag.withLock { value in
            defer { value = true }
            return !value
        }
    }

    /// The lines for a run's notes, each made safe for the terminal (the daemon's text may carry
    /// a guest's words) and bounded as `RunSummary` bounds them.
    static func noteLines(_ run: RunSummary?) -> [String] {
        RunSummary.boundedNotes(run?.notes ?? []).map {
            RunText.prefix + SafeText.clean($0, keepNewlines: false)
        }
    }

    /// Whether the terminal filter is on. A reply that does not say (an older daemon) means on.
    static func filterOn(_ reply: StartRunReply) -> Bool { reply.terminalFilter ?? true }

    /// Runs the terminal session and prints the result line. When the session ends, the daemon
    /// is asked for the run's final state, so a run the user stopped exits 130 (R15, M2).
    static func attach(
        _ terminal: FileHandle, runId: String, filterOn: Bool, connection: DaemonConnection,
        context: CLIContext, services: RunServices, guest: Bool = false,
        pasteImport: PasteImport? = nil
    ) async -> Int32 {
        let begin = services.clock()
        // F2: the session takes the detach key only when stdin is a terminal; say so once.
        if isatty(services.standard.input) == 1 {
            context.printError(RunText.detachHint)
        }
        let session = TerminalSession(
            daemon: terminal.fileDescriptor, standard: services.standard, filterOn: filterOn,
            signals: services.signals(), exitWait: services.exitWait,
            guest: guest, pasteImport: pasteImport)
        let outcome = await Task.detached { Result { try session.run() } }.value
        try? terminal.close()
        let elapsed = RunText.duration(services.clock().timeIntervalSince(begin))
        switch outcome {
        case .success(let result):
            if case .abandoned = result {
                context.printError(RunText.prefix + "stopped after " + elapsed)
                return result.exitStatus
            }
            if case .detached = result {
                context.printError(
                    RunText.prefix + "detached after " + elapsed + "; the run goes on")
                return result.exitStatus
            }
            if case .detachKey = result {
                // F2: the run goes on, for `attach` and for `run -i` alike. The daemon treats the
                // starter's leg like any other: closing it removes the leg and nothing more
                // (`TerminalFanOut.legGone`, E77; daemon test
                // `RunAttachTests.theRunGoesOnWhenEveryTerminalCloses` closes the start's own
                // terminal). The start's watch (M1) stops a run only when the client goes away
                // before the reply, and this session begins after the reply.
                for line in RunText.detachLines(runId: runId, elapsed: elapsed) {
                    context.printError(line)
                }
                return result.exitStatus
            }
            var exited = false
            if case .exited = result { exited = true }
            let (final, wasEnding) = await Self.finalRun(
                of: runId, connection: connection, services: services,
                settled: result == .daemonGone, exited: exited)
            // Plan ruling T16, point 4: the daemon's notes about the agent's state, before the
            // line that ends the run.
            for line in Self.noteLines(final) { context.printError(line) }
            let state = final?.state
            // A cut terminal of a run that was ending waited for its final state above.
            let waited = result == .daemonGone && wasEnding
            let live = state == .running || state == .paused
            switch result {
            case .exited where state != .interrupted:
                context.printError(
                    RunText.prefix
                        + RunText.resultLine(
                            elapsed: elapsed, folder: final?.outputFolder,
                            changes: await Self.changeCount(
                                of: runId, connection: connection, services: services)))
            // Ruling T18, E-5: a daemon that answers with a final state did not go away, whether
            // or not an earlier answer showed the run ending.
            case .daemonGone where state == .completed:
                // The run ended on its own while its end work went on: as for an exit frame.
                context.printError(
                    RunText.prefix
                        + RunText.resultLine(
                            elapsed: elapsed, folder: final?.outputFolder,
                            changes: await Self.changeCount(
                                of: runId, connection: connection, services: services)))
                return Self.status(of: final?.exitCode)
            case .daemonGone where state == .failed:
                context.printError(RunText.prefix + "the run failed after " + elapsed)
                return ExitStatus.failure
            case .daemonGone where waited && live:
                // Ruling T18, E-4: the wait ran out while the run was still being stopped.
                context.printError(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run is still ending")
                return Self.disconnectedStatus
            case .daemonGone where live:
                // The daemon answers and the run goes on: only this terminal was cut (B-2).
                context.printError(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run goes on")
                return Self.disconnectedStatus
            case .daemonGone where state != .interrupted:
                context.printError(
                    RunText.prefix + "the Aviary daemon went away after " + elapsed
                        + "; the run was interrupted")
            case .abandoned, .detached, .detachKey:
                break
            default:
                // Interrupted while the daemon still answers: the user stopped it.
                context.printError(RunText.prefix + "stopped after " + elapsed)
                return RunExit.stopped
            }
            return result.exitStatus
        case .failure:
            context.printError(RunText.prefix + "the terminal connection failed.")
            return ExitStatus.failure
        }
    }

    /// The run's state as the daemon has it, or nil when the daemon cannot say. A state that is
    /// not final yet is asked for again a few times: the end of the stream can come first.
    /// After the agent exited, a run that is still live may be saving the agent's state (plan
    /// ruling T15, at most 60 seconds), so the question is asked again until `saveWait` has
    /// passed. A cut terminal of a run the daemon says is `ending` (a Stop began, or the end
    /// work is in progress) waits as long; `ending` in the result says that it did.
    /// Ruling T18, E-3: the whole wait, the questions included, ends `saveWait` after it began
    /// by `services.clock()`, however many questions it took.
    private static func finalRun(
        of runId: String, connection: DaemonConnection, services: RunServices,
        settled: Bool = false, exited: Bool = false
    ) async -> (run: RunSummary?, ending: Bool) {
        let final: Set<RunState> = [.completed, .failed, .interrupted]
        let deadline = services.clock().addingTimeInterval(Self.saveWait)
        var state: RunSummary?
        var attempt = 0
        var ending = false
        while true {
            let left = max(0, deadline.timeIntervalSince(services.clock()))
            do {
                state = try await DaemonCall.within(
                    min(services.stateTimeout, left), closing: connection
                ) { try await connection.getRun(runId) }
            } catch {
                // The wait ran out during a later question: the last answer stands.
                if attempt > 0, services.clock() >= deadline { return (state, ending) }
                return (nil, ending)
            }
            if let state, final.contains(state.state) { return (state, ending) }
            let live = state.map { $0.state == .running || $0.state == .paused } ?? false
            if live, state?.ending == true { ending = true }
            // A cut terminal of a live run that is not ending needs no wait: the state will not
            // change for it.
            if settled, live, !ending { return (state, ending) }
            attempt += 1
            let long = (exited || ending) && live
            if !long, attempt >= 6 { return (state, ending) }
            if services.clock() >= deadline { return (state, ending) }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// The number of files in the run's change set, or nil when it has none or the daemon cannot
    /// say. A failed question only leaves the count out of the result line.
    private static func changeCount(
        of runId: String, connection: DaemonConnection, services: RunServices
    ) async -> Int? {
        guard
            let sets = try? await DaemonCall.within(
                services.stateTimeout, closing: connection,
                { try await connection.changeSets(runId: runId) }),
            let last = sets.last
        else { return nil }
        return last.changeSet.stats?.total ?? last.total
    }

    /// The exit status for a run that completed with `code` (R15): the code when it fits,
    /// else the internal failure status. Spec is silent: a run whose code is not known exits 0, as its agent ended well.
    static func status(of code: Int?) -> Int32 {
        guard let code else { return 0 }
        return (0...255).contains(code) ? Int32(code) : ExitStatus.failure
    }

    /// Spec is silent: how long the client waits for a save at the end. 75 seconds, the save's
    /// limit of 60 seconds and room for stopping the VM, asked every 200 ms.
    static let saveWait: TimeInterval = 75

    func makeRequest(context: CLIContext, services: RunServices) -> StartRunRequest {
        let folder = URL(fileURLWithPath: context.currentDirectory).resolvingSymlinksInPath().path
        let root = RunEnvironment.projectRoot(of: folder, home: context.homeDirectory)
        let size = RunEnvironment.terminalSize(services.standard)
        let environment = RunEnvironment.allowed(context.environment)
        var request = StartRunRequest(
            agentId: agent, projectRoot: root, workingFolder: folder,
            columns: size.columns, rows: size.rows,
            term: environment["TERM"] ?? "xterm-256color", environment: environment,
            arguments: arguments,
            stdin: RunEnvironment.kind(services.standard.input),
            stdout: RunEnvironment.kind(services.standard.output),
            stderr: RunEnvironment.kind(services.standard.error))
        request.profile = profile
        request.filesystemMode = fs == nil ? nil : .isolated
        request.networkMode = net.flatMap { NetworkMode(rawValue: $0) }
        request.allow = allow.isEmpty ? nil : allow
        request.changeApply = apply == nil ? nil : .manual
        request.vmProfile = vm
        request.cpus = cpus.flatMap(Self.cpuCount)
        request.memory = memory
        request.volumes = volumes.isEmpty ? nil : volumePaths(in: context)
        request.model = model
        request.effort = effort
        request.contextSize = contextSize
        request.mcpAllow = mcpAllowList
        request.signIn = signIn
        request.ports = ports.isEmpty ? nil : ports
        request.deny = deny.isEmpty ? nil : deny
        request.blockAddresses = block.isEmpty ? nil : block
        request.blockCountries = countryList
        request.bypass = bypass.isEmpty ? nil : bypass
        request.waitForImage = waitImage ? true : nil
        request.imageTag = imageTag.flatMap(CustomImageTag.init)
        request.noSavedState = noSavedState ? true : nil
        // Amendment C69: the prompt as the request's own field, never as an agent argument.
        // `refusal` checked it already; a text the rule refuses is not sent.
        request.prompt = promptText.flatMap(RunPrompt.init)
        return request
    }
}
