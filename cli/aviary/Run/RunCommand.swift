import ArgumentParser
import AviaryConfig
import AviaryKit
import Foundation
import Synchronization

/// `aviary run`: start a run. By default it goes on in the
/// background and the command prints its id; `-i` attaches the terminal. What the shims call.
///
/// Flags the first version does not support are parsed and refused with exit 64.
struct RunCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Start a run in the background; with -i, attach the terminal.",
        discussion: """
            By default the run goes on in the background: the command prints the run id and \
            `aviary attach <id>`, then exits 0. Use -i to attach the terminal as the run starts.
            When the base image is missing or out of date, for example after an update of Aviary, \
            the run first waits for a new one. That takes 10 to 40 minutes, or longer on a slow network.
            --prompt must be the last flag. It takes all the words after it, joins them with \
            spaces and gives them to the agent as its last argument. It cannot be used with \
            agent arguments after `--`.
            --task runs one task with nobody there: the command waits for its end and prints the \
            result. Every access request of such a run is denied at once. To a file or a pipe, \
            text and patch are written as the program made them, control characters included.

            The exit status of --task is the program's own, or:
              1    the program called its result an error, or its result is not known
              64   the command is not valid
              69   there is no room for the run, or its image cannot be built
              70   the run failed or was interrupted, no sign-in, or the output is not whole
              75   the Aviary daemon stopped, started again or does not answer; try again
              78   the configuration does not allow the run
              122  a ceiling of cost of the model gateway ended the run
              123  the run reached its limit of model calls (run.maxModelCalls)
              124  the run reached its time limit (run.maxMinutes)
              130  the run was stopped, or Control-C here; 143 for SIGTERM

            `aviary run export <run> -o <file>` writes a run's local log to a file.
            """,
        subcommands: [Export.self])

    // A terminal the daemon cut while the run goes on exits 74 (EX_IOERR), apart
    // from 75, a daemon that is gone.
    static let disconnectedStatus: Int32 = 74

    /// The sentence.
    static let notInThisVersion = "not in this version of Aviary"

    // The often used options have a short name. `-p` is kept for `--port`, so `--prompt` has none.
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
            "The file system mode: isolated (default) works on a copy you review; direct shares "
                + "the project folder itself. Default: from the configuration files.",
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
    // The firewall and the bypass list for this run.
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
    //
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
                + ". - _ [ ], at most 64 characters. Default: from the configuration files, else "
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
    // No short form.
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
    // The tag is checked by the one tag rule before any call.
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
    /// Hidden: gives the run the SSH gate. For tests and the desktop
    /// setup; it is not in the help or the reference.
    @Flag(name: .long, help: ArgumentHelp(visibility: .hidden))
    var ssh = false
    @Option(
        name: .long,
        help: ArgumentHelp(
            "Where the browser's sign-ins stay: run, project or all. Default: project.",
            valueName: "scope"))
    var browserScope: String?
    @Flag(
        name: [.customShort("i"), .long],
        help: ArgumentHelp(
            "Attach this terminal as the run starts. Default: at a terminal the run goes on "
                + "in the background; from a script or a pipe it is attached."))
    var interactive = false
    @Flag(
        name: .long,
        help: ArgumentHelp(
            "Keep the run up until you stop it or quit Aviary: it comes back when Aviary starts "
                + "again. Not with agent arguments after --. Default: from the "
                + "configuration files."))
    var keepRunning = false
    @Option(
        name: .long,
        help: ArgumentHelp(
            "When a kept run comes back: after-restart, always or never. Needs --keep-running "
                + "or run.keepRunning. Default: from the configuration files.",
            valueName: "rule"),
        completion: .list(KeepRunningWords.rules))
    var restart: String?
    //
    @Option(
        name: .long, parsing: .unconditional,
        help: ArgumentHelp(
            "Do one task with nobody there, wait for its end and print the result. `-` reads the "
                + "text from standard input. Not with --prompt, -i, --keep-running or --restart. "
                + "Default: none.",
            valueName: "text"))
    var task: String?
    @Option(
        name: .long,
        help: ArgumentHelp(
            "What --task prints: text (the last message), patch (the changed files as a unified "
                + "diff) or json. Default: text.",
            valueName: "form"),
        completion: .list(TaskOutput.allCases.map(\.rawValue)))
    var output: String?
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
    /// blocked for this run, so the default KP is lifted. An empty word would be
    /// easy to lose in a shell, so a plain word is used.
    static let noCountry = "none"

    /// The `--block-country` list as the request carries it: nil when the option is not given,
    /// empty for `none` alone, else the codes as given (the daemon checks them).
    var countryList: [String]? {
        if blockCountries.isEmpty { return nil }
        return blockCountries == [Self.noCountry] ? [] : blockCountries
    }

    /// The word that, given alone to `--mcp-allow`, sends an empty list: the agent loads no MCP
    /// server. The same word as `--block-country none`.
    static let noMcpServer = "none"

    /// The `--mcp-allow` list as the request carries it: nil when the option is not given,
    /// empty for `none` alone, else the names as given.
    var mcpAllowList: [String]? {
        if mcpAllow.isEmpty { return nil }
        return mcpAllow == [Self.noMcpServer] ? [] : mcpAllow
    }

    /// The arguments the agent gets: those after `--`, or the prompt as one last argument.
    /// The guest's limits apply to all of them. The request carries the prompt as its own
    /// field, so `arguments` alone go as the agent's arguments.
    var agentArguments: [String] {
        promptText.map { arguments + [$0] } ?? arguments
    }

    /// The words of `--prompt` as one text, or nil without `--prompt`.
    var promptText: String? {
        prompt.isEmpty ? nil : prompt.joined(separator: " ")
    }

    /// Why the flags are refused, or `nil` when they are accepted. The text is final.
    func refusal(known: [String] = AgentCatalog.fallbackIDs) -> String? {
        if !known.contains(agent) {
            return "--agent \(shown(agent)) is \(Self.notInThisVersion); use --agent "
                + known.joined(separator: " or --agent ")
        }
        if model == "auto" {
            return "auto is no longer a model; leave the flag out to use the agent's default"
        }
        if keepRunning, !arguments.isEmpty { return KeepRunningWords.argumentsRefusal }
        if let restart, RestartRule(rawValue: restart) == nil {
            return KeepRunningWords.ruleRefusal(shown(restart))
        }
        if let problem = taskRefusal() { return problem }
        if !prompt.isEmpty {
            if !arguments.isEmpty {
                return "--prompt cannot be used with agent arguments after --"
            }
            if prompt.joined(separator: " ").allSatisfy(\.isWhitespace) {
                return "--prompt needs at least one word"
            }
            let text = prompt.joined(separator: " ")
            // The agent would read a leading dash as one of its own options.
            if text.hasPrefix("-") {
                return "--prompt cannot start with a dash; the agent would read it as an option"
            }
        }
        // The guest takes at most 1,024 bytes an argument and no control characters except
        // tab and line breaks. Refused here, before a VM boots.
        if agentArguments.count > GuestLimits.clientArguments {
            return "too many agent arguments (the most is \(GuestLimits.clientArguments))"
        }
        for argument in arguments where !GuestLimits.acceptsArgument(argument) {
            if argument.utf8.count > GuestLimits.argumentBytes {
                return "an agent argument is \(argument.utf8.count) bytes long; the most is "
                    + "\(GuestLimits.argumentBytes)"
            }
            return "an agent argument holds a control character; only tab and line breaks "
                + "are allowed"
        }
        // A prompt over one argument goes to a file in the run,
        // so only the prompt's own limit holds, and the guest's rule on control characters.
        if let text = promptText {
            if let problem = Self.textProblem(text, "prompt") { return problem }
        }
        if let fs {
            if fs != "isolated" && fs != "direct" {
                return "--fs must be isolated or direct, not \(shown(fs))"
            }
        }
        if user != nil { return "--user is \(Self.notInThisVersion)" }
        if let apply {
            if apply == "automatic" { return "--apply automatic is \(Self.notInThisVersion)" }
            if apply != "manual" {
                return "--apply must be manual or automatic, not \(shown(apply))"
            }
        }
        if let browserScope, BrowserScopeName(rawValue: browserScope) == nil {
            return "--browser-scope must be run, project or all, not \(shown(browserScope))"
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

    /// Why a prompt or a task text is refused, or nil.
    static func textProblem(_ text: String, _ name: String) -> String? {
        if !RunPrompt.isValid(text) {
            return "the \(name) must be 1 to \(RunPrompt.maxBytes) bytes and hold no NUL "
                + "character (it is \(text.utf8.count) bytes)"
        }
        if !text.unicodeScalars.allSatisfy({ scalar in
            scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D
                || !((0x00...0x1F).contains(scalar.value)
                    || (0x7F...0x9F).contains(scalar.value))
        }) {
            return "the \(name) holds a control character; only tab and line breaks are allowed"
        }
        return nil
    }

    /// Why `--task` and `--output` are refused, or nil. The text itself is checked by
    /// `taskText`, since it may come from standard input.
    func taskRefusal() -> String? {
        if let output, TaskOutput(rawValue: output) == nil {
            return "--output must be text, patch or json, not \(shown(output))"
        }
        guard let task else { return output == nil ? nil : "--output needs --task" }
        // The option takes the next word whatever it is, so a text may start with a dash. One word
        // with two dashes is a forgotten text, not a task.
        if task.hasPrefix("--"), !task.contains(where: \.isWhitespace) {
            return "--task needs a text, not the option \(shown(task))"
        }
        if !prompt.isEmpty { return "--task cannot be used with --prompt; give one of them" }
        if interactive {
            return "--task cannot be used with -i: a task runs with nobody at a terminal"
        }
        if keepRunning {
            return "--task cannot be used with --keep-running: a task ends with its program"
        }
        if restart != nil {
            return "--task cannot be used with --restart: a task ends with its program"
        }
        return nil
    }

    /// The text of `--task`, read and checked.
    func taskText(_ value: String, services: RunServices) -> Result<String, TaskText.UsageProblem> {
        TaskText.read(value, input: services.standard.input).flatMap { text in
            if text.allSatisfy(\.isWhitespace) {
                return .failure(.init("--task needs at least one word"))
            }
            if let problem = Self.textProblem(text, "task") { return .failure(.init(problem)) }
            return .success(text)
        }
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

    /// Why `--mcp-allow` is refused, or `nil`. `none` must be given alone; any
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
                // The id comes with the first line, so a run whose starter went away can be
                // found and stopped.
                if let id = progress.runId, Self.firstTime(announced) {
                    let shown = SafeText.clean(id, keepNewlines: false)
                    let line =
                        RunText.prefix + "run " + shown + " (stop it with: aviary stop " + shown
                        + ")"
                    if let waiting {
                        waiting.note(context.style.note(line))
                    } else {
                        context.printNote(line)
                    }
                }
                let text = SafeText.clean(progress.text, keepNewlines: false)
                // The secret-file count of a Direct mount run stays on
                // screen; the spinner would overwrite it.
                if text.hasPrefix(Self.directProgressPrefix) {
                    let line = RunText.prefix + text
                    if let waiting {
                        waiting.note(context.style.note(line))
                    } else {
                        context.printNote(line)
                    }
                } else if let waiting {
                    waiting.update(text)
                } else {
                    context.printNote(RunText.prefix + text)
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
        if let message = refusal(known: AgentCatalog.load(context).ids)
            ?? volumeRefusal(in: context)
        {
            context.printError("aviary: " + message)
            return ExitStatus.usage
        }
        var request = makeRequest(context: context, services: services)
        if restart != nil, !keepRunning,
            Self.projectKeepsRunning(context, folder: request.projectRoot) == false
        {
            context.printError("aviary: " + KeepRunningWords.restartRefusal)
            return ExitStatus.usage
        }
        if let task {
            switch taskText(task, services: services) {
            case .success(let text):
                request.prompt = RunPrompt(text)
                request.interaction = .nobody
                request.life = .task
            case .failure(let problem):
                context.printError("aviary: " + problem.text)
                return ExitStatus.usage
            }
        }
        if fs == "direct" || profile == "direct" || profile == "full-access" {
            context.printError(Self.directNotice(folder: request.projectRoot))
        }
        // Without a terminal on stdin and stdout (a pipe, a script) the run is attached, so
        // its output and exit status reach the caller. Only a person at a terminal gets the
        // background default.
        // A task has no terminal at all.
        let attached =
            task == nil && (interactive || !services.atTerminal(services.standard))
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
        // At a terminal only, a start without a sign-in offers one, then tries once more.
        // Not for a task: nobody is there to answer.
        if task == nil, case .failed(let error) = attempt, error.code == .credentialMissing,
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
            context.printNote(RunText.prefix + SafeText.clean(warning, keepNewlines: false))
        }
        if keepRunning || restart != nil {
            context.printError(KeepRunningWords.notice(rule: restart))
        }
        if !noBanner, !started.reply.banner.isEmpty {
            context.printNote(SafeText.block(started.reply.banner))
        }
        if task != nil {
            try? started.terminal?.close()
            return await TaskRun(
                runId: started.reply.runId,
                output: output.flatMap(TaskOutput.init(rawValue:)) ?? .text, context: context,
                services: services
            ).follow(connection)
        }
        if !attached {
            // A detached start has no terminal; one that arrives is closed unread.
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

    /// What the configuration files and the policy say of `run.keepRunning` for `folder`; nil
    /// when they can't be resolved, and then the daemon's own refusal is what the person sees.
    static func projectKeepsRunning(_ context: CLIContext, folder: String) -> Bool? {
        let session = ConfigSession(
            context: context, root: ConfigRoot(homeDirectory: context.homeDirectory))
        let snapshot = session.loader.load()
        let resolver = RunConfigResolver(loader: session.loader)
        let resolved: RunConfigResolver.Resolved?
        do throws(AviaryError) {
            resolved = try resolver.resolve(snapshot, projectFolder: folder)
        } catch  where error.code == .notFound {
            resolved = try? resolver.resolve(snapshot, projectFolder: nil)
        } catch {
            resolved = nil
        }
        return resolved.map { $0.config.run.keepRunning == true }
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
    /// is asked for the run's final state, so a run the user stopped exits 130.
    static func attach(
        _ terminal: FileHandle, runId: String, filterOn: Bool, connection: DaemonConnection,
        context: CLIContext, services: RunServices, guest: Bool = false, outputOnly: Bool = false,
        pasteImport: PasteImport? = nil
    ) async -> Int32 {
        let begin = services.clock()
        // The session takes the detach key only when stdin is a terminal; say so once.
        if outputOnly {
            context.printNote(RunText.taskHint)
        } else if isatty(services.standard.input) == 1 {
            context.printNote(RunText.detachHint)
        }
        let session = TerminalSession(
            daemon: terminal.fileDescriptor, standard: services.standard, filterOn: filterOn,
            signals: services.signals(), exitWait: services.exitWait,
            guest: guest, outputOnly: outputOnly, pasteImport: pasteImport)
        let outcome = await session.runOnOwnThread()
        try? terminal.close()
        let elapsed = RunText.duration(services.clock().timeIntervalSince(begin))
        switch outcome {
        case .success(let result):
            if case .abandoned = result {
                context.printNote(RunText.prefix + "stopped after " + elapsed)
                return result.exitStatus
            }
            if case .detached = result {
                context.printNote(
                    RunText.prefix + "detached after " + elapsed + "; the run goes on")
                return result.exitStatus
            }
            if case .detachKey = result {
                // The run goes on, for `attach` and for `run -i` alike. The daemon treats the
                // starter's leg like any other: closing it removes the leg and nothing more
                // (`TerminalFanOut.legGone`, E77; daemon test
                // `RunAttachTests.theRunGoesOnWhenEveryTerminalCloses` closes the start's own
                // terminal). The start's watch stops a run only when the client goes away
                // before the reply, and this session begins after the reply.
                for line in RunText.detachLines(runId: runId, elapsed: elapsed) {
                    context.printNote(line)
                }
                return result.exitStatus
            }
            var exited = false
            if case .exited = result { exited = true }
            let (final, wasEnding) = await Self.finalRun(
                of: runId, connection: connection, services: services,
                settled: result == .daemonGone, exited: exited)
            // The daemon's notes about the agent's state, before the
            // line that ends the run.
            for line in Self.noteLines(final) { context.printNote(line) }
            let state = final?.state
            // A cut terminal of a run that was ending waited for its final state above.
            let waited = result == .daemonGone && wasEnding
            let live = state == .running || state == .paused
            switch result {
            case .exited where state != .interrupted:
                context.printNote(
                    RunText.prefix
                        + RunText.resultLine(
                            elapsed: elapsed, folder: final?.outputFolder,
                            changes: await Self.changeCount(
                                of: runId, connection: connection, services: services)))
            // A daemon that answers with a final state did not go away, whether
            // or not an earlier answer showed the run ending.
            case .daemonGone where state == .completed:
                // The run ended on its own while its end work went on: as for an exit frame.
                context.printNote(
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
                // The wait ran out while the run was still being stopped.
                context.printNote(
                    RunText.prefix + "this terminal was disconnected after " + elapsed
                        + "; the run is still ending")
                return Self.disconnectedStatus
            case .daemonGone where live:
                // The daemon answers and the run goes on: only this terminal was cut.
                context.printNote(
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
                context.printNote(RunText.prefix + "stopped after " + elapsed)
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
    /// After the agent exited, a run that is still live may be saving the agent's state (at most 60 seconds), so the question is asked again until `saveWait` has
    /// passed. A cut terminal of a run the daemon says is `ending` (a Stop began, or the end
    /// work is in progress) waits as long; `ending` in the result says that it did.
    /// The whole wait, the questions included, ends `saveWait` after it began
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

    /// The exit status for a run that completed with `code`: the code when it fits,
    /// else the internal failure status. A run whose code is not known exits 0, as its agent ended well.
    static func status(of code: Int?) -> Int32 {
        guard let code else { return 0 }
        return (0...255).contains(code) ? Int32(code) : ExitStatus.failure
    }

    /// How long the client waits for a save at the end. 75 seconds, the save's
    /// limit of 60 seconds and room for stopping the VM, asked every 200 ms.
    static let saveWait: TimeInterval = 75

    /// A progress line that starts so is shown as a note, not as a step of the spinner.
    static let directProgressPrefix = "Direct mount: "

    /// The one line shown before a Direct mount run starts.
    static func directNotice(folder: String) -> String {
        let name = SafeText.clean(
            URL(fileURLWithPath: folder).lastPathComponent, keepNewlines: false)
        return "Direct mount: the agent will write \(name) directly. Changes appear in your "
            + "folder immediately, Aviary can't undo them, and files the agent writes, such as "
            + "git hooks or build scripts, can run on your Mac when your own tools use them. "
            + "This stops mistakes, not an agent that tries to get around it: use Direct mount "
            + "only with an agent you trust."
    }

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
        request.filesystemMode = fs.flatMap { FilesystemMode(rawValue: $0) }
        request.networkMode = net.flatMap { NetworkMode(rawValue: $0) }
        request.allow = allow.isEmpty ? nil : allow
        request.changeApply = apply == nil ? nil : .manual
        request.vmProfile = vm
        request.cpus = cpus.flatMap(Self.cpuCount)
        request.memory = memory
        request.volumes = volumes.isEmpty ? nil : volumePaths(in: context)
        request.model = model
        request.effort = effort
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
        request.ssh = ssh ? true : nil
        request.browserScope = browserScope
        request.keepRunning = keepRunning ? true : nil
        request.restart = restart
        // The prompt as the request's own field, never as an agent argument.
        // `refusal` checked it already; a text the rule refuses is not sent.
        request.prompt = promptText.flatMap(RunPrompt.init)
        return request
    }
}

/// The words of `--browser-scope`; the daemon holds the same three.
private enum BrowserScopeName: String { case run, project, all }
