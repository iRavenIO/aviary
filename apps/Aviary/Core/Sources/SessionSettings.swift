import AviaryKit
import Foundation
import Observation
import os

/// The three calls of the Session settings part.
public protocol RunPolicyClient: Sendable {
    func runPolicy(runId: String) async throws -> RunPolicyReply
    /// Adds an allowed host to a live run (`allowRule`).
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply
    /// Switches the network mode of a live run.
    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply
    /// Saves the agent's permission mode; it holds from the agent's next start.
    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
}

/// The wording of the part, as plain text.
public enum SessionSettingsText {
    public static let networkFixed = "Fixed for this run"
    public static let permissionsNextStart = "Applies at the next start of the agent"
    /// The note under the Network picker of a run that is not running.
    public static let networkNextStartNote = "Applies at the next start of the run"
    /// What the two choices do. The stored values stay `ask` and `skip`.
    public static let permissionsHelp =
        "Ask each time: the agent asks before it runs a tool or edits a file. "
        + "Allow all: the agent runs tools and edits files without asking. It still cannot leave "
        + "the VM or pass the network rules."
    public static let openModeRow = "All hosts are allowed (open mode)"
    public static let permissionsFixed = "Fixed by open network mode"
    public static let networkKey = "Network"
    public static let permissionsKey = "Permissions"

    /// Whether a text is a model name by the daemon's own pattern: 1 to 64
    /// ASCII letters, digits, `.`, `-`, `_`, `[` or `]`, not starting with `-`. Nothing is
    /// trimmed.
    public static func isModelName(_ name: String) -> Bool {
        // Byte by byte, as the daemon checks: a comparison of characters would let a sign such
        // as U+212A (Kelvin) pass as `K`.
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= 64, bytes[0] != UInt8(ascii: "-") else {
            return false
        }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"),
                UInt8(ascii: "_"), UInt8(ascii: "["), UInt8(ascii: "]"):
                true
            default: false
            }
        }
    }

    public static func agentPermissionMode(_ mode: AgentPermissionMode) -> String {
        switch mode {
        case .ask: "Ask each time"
        case .acceptEdits: "Accept edits"
        case .skip: "Allow all"
        }
    }

    /// The one sentence a switch of the network mode asks about.
    public static func networkConfirmation(for mode: NetworkMode) -> String {
        switch mode {
        case .open: "Every host becomes reachable for this run."
        case .allowlist: "Open connections outside the rules are closed."
        case .blocked:
            "Only the agent's own service stays reachable. Every other connection is closed."
        case .agentMcp:
            "Only the agent's own service and its MCP servers stay reachable. Every other "
                + "connection is closed."
        }
    }

    public static let networkModes: [NetworkMode] = [.allowlist, .open, .blocked]

    /// The picker's title of a mode. Blocked names the agent when it is known,
    /// such as "Blocked: only Claude Code's own service".
    public static func networkModeOption(_ mode: NetworkMode, agent: String?) -> String {
        guard mode == .blocked else { return networkMode(mode) }
        let name = agent.map { EventRows.safe($0, limit: 40) }.flatMap { $0.isEmpty ? nil : $0 }
        return "Blocked: only " + (name.map { $0 + "'s" } ?? "the agent's") + " own service"
    }

    /// The name the agent's definition gives, or nil for an agent with none.
    public static func agentName(id: String?) -> String? {
        id.flatMap { ModelCatalog.shared.names[$0] }
    }

    /// The permission mode the agent was started with, or nil for a run
    /// recorded before it was kept.
    public static func startedWith(_ mode: AgentPermissionMode?) -> String? {
        mode.map { "Started with: " + agentPermissionMode($0) }
    }

    /// The permission mode the next start of the agent takes.
    public static func nextStart(_ mode: AgentPermissionMode) -> String {
        "Next start: " + agentPermissionMode(mode)
    }

    /// The network mode the next start of a run that is not running takes.
    public static func nextStart(network mode: NetworkMode) -> String {
        "Next start: " + networkMode(mode)
    }

    /// The live mode the agent's hook reported last.
    public static func now(_ mode: AgentLiveMode) -> String {
        "Now: " + mode.label
    }

    /// A live set typed its presses and no report has answered yet.
    /// It never claims the change worked.
    public static func waiting(_ mode: AgentLiveMode) -> String {
        "Asked for \(mode.label), waiting for the agent to confirm."
    }

    /// A live set was answered with another mode than the one asked for.
    public static func notTaken(_ mode: AgentLiveMode) -> String {
        "The change did not take: the agent is in \(mode.label)."
    }

    /// Why the mode shown can differ from the one the agent uses now.
    public static let permissionsShiftTab =
        "The agent can change its own mode with shift+tab in its terminal."
    /// The modes the picker offers. The daemon takes no `acceptEdits` (nothing backs it), so it
    /// is only shown when a reply carries it.
    public static let permissionModes: [AgentPermissionMode] = [.ask, .skip]

    /// The picker's options for a run whose mode is `current`.
    public static func permissionOptions(current: AgentPermissionMode) -> [AgentPermissionMode] {
        permissionModes.contains(current) ? permissionModes : permissionModes + [current]
    }

    public static func networkMode(_ mode: NetworkMode) -> String {
        switch mode {
        case .allowlist, .open: RunSettingKey.networkModeLabel(mode.rawValue) ?? mode.rawValue
        case .blocked: "Blocked"
        case .agentMcp: "Agent and its MCP servers only"
        }
    }

    public static func filesystemMode(_ mode: FilesystemMode) -> String {
        switch mode {
        case .isolated: "Isolated"
        case .direct: "Direct"
        }
    }

    public static func changeApplyMode(_ mode: ChangeApplyMode) -> String {
        switch mode {
        case .manual: "Manual"
        case .automatic: "Automatic"
        }
    }

    /// The lines above the rules. Credential slots are shown by name only.
    public static func lines(_ policy: RunPolicyReply) -> [SessionLine] {
        var out = [
            SessionLine(key: "Profile", value: EventRows.safe(policy.profile, limit: 80)),
            SessionLine(key: networkKey, value: networkMode(policy.networkMode)),
            SessionLine(
                key: "Files",
                value: policy.filesystemMode == .isolated
                    ? RunEnvironmentText.copyWithReview : filesystemMode(policy.filesystemMode)),
        ]
        if let apply = policy.changeApplyMode {
            out.append(SessionLine(key: "Changes", value: changeApplyMode(apply)))
        }
        let slots = policy.credentialSlots.map { EventRows.safe($0, limit: 64) }
        out.append(
            SessionLine(
                key: "Credentials", value: slots.isEmpty ? "None" : slots.joined(separator: ", ")))
        out.append(
            SessionLine(
                key: permissionsKey, value: agentPermissionMode(policy.agentPermissionMode)))
        return out
    }

    /// One row of the Allowed part: equal rules are shown once, and the row keeps the ids of all
    /// of them, so a removal takes each one out.
    public struct MergedRule: Equatable, Sendable {
        public let ids: [String]
        public let title: String
        public let detail: String?
        public let hasCredential: Bool
        /// Every rule of the row was added during the run.
        public let addedDuringRun: Bool
        /// Every rule of the row can be removed.
        public let removable: Bool
    }

    /// Rules with the same host, port, methods, paths and credential are one row.
    public static func mergedRules(_ rules: [RunPolicyRule]) -> [MergedRule] {
        struct Key: Hashable {
            let host: String
            let port: Int?
            let methods: [String]
            let paths: [String]
            let credential: Bool
        }
        var order: [Key] = []
        var groups: [Key: [RunPolicyRule]] = [:]
        for rule in rules {
            let key = Key(
                host: rule.host.lowercased(), port: rule.port,
                methods: Set(rule.methods.map { $0.uppercased() }).sorted(),
                paths: Set(rule.paths).sorted(), credential: rule.hasCredential)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(rule)
        }
        return order.map { key in
            let group = groups[key] ?? []
            let first = group[0]
            return MergedRule(
                ids: group.map(\.id), title: ruleTitle(first), detail: ruleDetail(first),
                hasCredential: key.credential, addedDuringRun: group.allSatisfy(\.addedDuringRun),
                removable: group.allSatisfy(\.removable))
        }
    }

    /// "api.example.com:443", or just the host when the rule has no port.
    public static func ruleTitle(_ rule: RunPolicyRule) -> String {
        let host = EventRows.safe(rule.host, limit: 255)
        return rule.port.map { "\(host):\($0)" } ?? host
    }

    /// Methods and paths of a rule, when it has any: "GET, POST · /v1/*".
    public static func ruleDetail(_ rule: RunPolicyRule) -> String? {
        var parts: [String] = []
        if !rule.methods.isEmpty {
            parts.append(rule.methods.map { EventRows.safe($0, limit: 16) }.joined(separator: ", "))
        }
        if !rule.paths.isEmpty {
            parts.append(rule.paths.map { EventRows.safe($0, limit: 120) }.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }
}

/// What the Session settings part of one run shows and does. It reads the policy from the
/// daemon and changes it only through the daemon: a change shows after the policy is read
/// again, never before.
@MainActor @Observable
public final class SessionSettingsModel {
    public private(set) var policy: RunPolicyReply?
    /// The error of the last failed load or change, as one sentence; nil when there is none.
    public private(set) var errorText: String? {
        didSet {
            if errorText != nil { failures += 1 }
            AppLog.showed(errorText, on: "SessionSettings")
        }
    }
    /// How many failures were set, so the same one twice shows its toast again.
    public private(set) var failures = 0
    public private(set) var isBusy = false
    /// The text of the host field.
    public var hostInput = ""

    public static let loadFailed = "The session settings could not be read."
    public static let changeFailed = "The change could not be made."
    public static let refreshFailed = "The change was made, but the list could not be refreshed."

    @ObservationIgnored private let client: any RunPolicyClient
    @ObservationIgnored public let runId: String
    @ObservationIgnored private var loading = false

    public init(
        client: any RunPolicyClient, runId: String,
        agentId: String? = nil, startPermissionMode: AgentPermissionMode? = nil,
        permissionMode: AgentLiveMode? = nil, permissionModeAsked: AgentLiveMode? = nil
    ) {
        self.client = client
        self.runId = runId
        self.agentId = agentId
        self.startPermissionMode = startPermissionMode
        self.permissionMode = permissionMode
        self.permissionModeAsked = permissionModeAsked
    }

    /// The live mode the agent's hook reported last; nil when none
    /// did, and the panel keeps the tier 1 wording.
    public var permissionMode: AgentLiveMode?
    /// The mode a live set asked for that no report answered yet.
    public var permissionModeAsked: AgentLiveMode?
    /// Why the last change did not move the agent's live mode; nil when it did or none was made.
    public private(set) var liveRefusal: String?

    /// The mode the last live set of this panel asked for, until the daemon's wait for it
    /// ended.
    private var liveAskedLast: AgentLiveMode?
    /// The reported mode when the wait of the last live set ended on another mode than the
    /// one asked for; nil otherwise.
    public private(set) var liveNotTaken: AgentLiveMode?

    /// Takes the live mode of a newer summary of the run. When the wait of the last live set
    /// ended (a report, or the next turn's end) on another mode, the panel says so.
    public func update(from run: RunSummary) {
        permissionMode = run.permissionMode
        permissionModeAsked = run.permissionModeAsked
        guard run.permissionModeAsked == nil, let asked = liveAskedLast else { return }
        liveAskedLast = nil
        liveNotTaken = run.permissionMode.flatMap { $0 == asked ? nil : $0 }
    }

    /// The run's agent, for the Blocked option's title.
    @ObservationIgnored public let agentId: String?
    /// The permission mode the agent was started with; nil for an old run.
    public var startPermissionMode: AgentPermissionMode?

    /// The two permission facts the panel shows: what the agent was started
    /// with, when known, and what its next start takes, with the shift+tab note.
    public static func permissionFacts(
        started: AgentPermissionMode?, next: AgentPermissionMode,
        now: AgentLiveMode? = nil, asked: AgentLiveMode? = nil,
        notTaken: AgentLiveMode? = nil, refusal: String? = nil
    ) -> String {
        var out: [String] = []
        if let now { out.append(SessionSettingsText.now(now)) }
        if let asked { out.append(SessionSettingsText.waiting(asked)) }
        if let notTaken { out.append(SessionSettingsText.notTaken(notTaken)) }
        if let refusal { out.append(refusal) }
        if let started = SessionSettingsText.startedWith(started) { out.append(started) }
        out.append(SessionSettingsText.nextStart(next))
        out.append(SessionSettingsText.permissionsShiftTab)
        return out.joined(separator: "\n")
    }

    /// Controls show only while the daemon says the numbers come from a live run.
    public var canChange: Bool { policy?.live == true }

    /// Whether the network mode can be switched on this run.
    public var canSwitchNetwork: Bool { canChange && policy?.networkModeChangeable == true }

    /// Whether the network mode can be saved for the next start: the run is not running and the
    /// daemon reported the mode the next start takes.
    public var canSetNextNetwork: Bool {
        policy?.live == false && policy?.nextStartNetworkMode != nil
    }

    /// Whether the allowed hosts can be changed for the next start: the run is not running and
    /// the daemon reported the rules the next start takes.
    public var canSetNextHosts: Bool {
        policy?.live == false && policy?.nextStartRules != nil
    }

    /// Whether the agent's permission mode can be set. It only saves the project's setting, so
    /// it works for an ended run too; open network mode fixes it.
    public var canSetPermissions: Bool { policy?.agentPermissionsFixedByOpenMode == false }
    /// A network mode the person picked and has not yet confirmed. The picker still shows the
    /// run's own mode until the daemon has answered and the policy was read again.
    public private(set) var pendingNetworkMode: NetworkMode?
    /// One line per network switch, so a switch that did nothing shows in the log.
    static let log = Logger(subsystem: "com.iraven.aviary", category: "session-settings")

    /// The host the person typed, or the reason it cannot be sent.
    public enum HostCheck: Equatable, Sendable {
        case valid(String)
        case invalid(String)
    }

    /// Checks a host before it is sent: not empty, no spaces, no scheme, no path. A leading
    /// `*.` is allowed. The result is in lower case.
    public static func check(host raw: String) -> HostCheck {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.isEmpty { return .invalid("Type a host name.") }
        if host.contains("://") {
            return .invalid("Give the host only, without http:// or https://.")
        }
        if host.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return .invalid("A host name has no spaces.")
        }
        if host.contains("/") || host.contains("?") || host.contains("#") {
            return .invalid("Give the host only, without a path.")
        }
        if host.contains(":") || host.contains("@") {
            return .invalid("Give the host name only, without a port or a user.")
        }
        let name = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-._")
        if name.isEmpty || name.count > 253 || name.contains("*")
            || !name.allSatisfy({ allowed.contains($0) }) || name.hasPrefix(".")
        {
            return .invalid("That is not a host name.")
        }
        return .valid(host)
    }

    /// The longest rule id the app makes (the daemon's check is `^[a-z][a-z0-9-]*$`).
    public static let maxRuleIdLength = 63

    /// The id a rule for `host` gets. It follows the daemon's check for rule ids: a lower case
    /// letter first, then lower case letters, digits and hyphens. Two hosts never share an id:
    /// when a character had to be replaced (a dot, a star) or the name was cut, a short stable
    /// hash of the whole host is added.
    public static func ruleId(forHost host: String) -> String {
        let lower = host.lowercased()
        var name = ""
        var changed = false
        for ch in lower.unicodeScalars {
            let plain = (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9")
            if plain {
                name.unicodeScalars.append(ch)
            } else if ch == "-" && name.last != "-" && !name.isEmpty {
                name.append("-")
            } else {
                changed = true
                if name.last != "-" && !name.isEmpty { name.append("-") }
            }
        }
        while name.last == "-" { name.removeLast() }
        if name != lower { changed = true }
        let suffix = "-" + hash(of: lower)
        var id = "allow-" + name
        if changed || id.count > maxRuleIdLength {
            id = String(id.prefix(maxRuleIdLength - suffix.count))
            while id.last == "-" { id.removeLast() }
            id += suffix
        }
        return id
    }

    /// Ten hex digits of the 64 bit FNV-1a hash of the text: short and the same on every run.
    static func hash(of text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        let hex = String(value, radix: 16)
        return String(String(repeating: "0", count: 16 - hex.count) + hex).prefix(10).description
    }

    /// Reads the policy. A second call while one is running does nothing.
    public func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            policy = try await client.runPolicy(runId: runId)
            errorText = nil
        } catch {
            errorText = Self.describe(error, fallback: Self.loadFailed)
        }
    }

    /// Adds the host in the field to the run. The field is cleared and the list changes only
    /// after the daemon accepted it and the policy was read again.
    public func addHost() async {
        guard canChange || canSetNextHosts, !isBusy else { return }
        switch Self.check(host: hostInput) {
        case .invalid(let reason):
            errorText = reason
        case .valid(let host):
            isBusy = true
            defer { isBusy = false }
            do {
                _ = try await client.addHost(
                    runId: runId, ruleId: Self.ruleId(forHost: host), host: host)
            } catch {
                errorText = Self.describe(error, fallback: Self.changeFailed)
                return
            }
            hostInput = ""
            await reload()
        }
    }

    /// The person picked a network mode: it waits for one confirmation.
    public func requestNetworkMode(_ mode: NetworkMode) {
        guard canSwitchNetwork, !isBusy, mode != policy?.networkMode else { return }
        pendingNetworkMode = mode
    }

    public func cancelNetworkMode() { pendingNetworkMode = nil }

    /// Sends the confirmed switch; the mode shows only after the reload.
    ///
    /// The dialog's button passes the mode it showed: SwiftUI dismisses the dialog, and so calls
    /// `cancelNetworkMode()`, before the button's task runs, so the pending mode is gone by then.
    public func confirmNetworkMode(_ shown: NetworkMode? = nil) async {
        guard let mode = shown ?? pendingNetworkMode else {
            Self.log.notice("network switch skipped: no mode")
            return
        }
        pendingNetworkMode = nil
        guard canSwitchNetwork, !isBusy else {
            Self.log.notice(
                "network switch to \(mode.rawValue, privacy: .public) skipped: busy \(self.isBusy, privacy: .public)"
            )
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.setNetworkMode(runId: runId, mode: mode)
            Self.log.notice("network switch to \(mode.rawValue, privacy: .public) sent")
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            Self.log.notice("network switch to \(mode.rawValue, privacy: .public) failed")
            return
        }
        await reload()
    }

    /// Saves the network mode a run that is not running takes at its next start. It needs
    /// no confirmation, since nothing changes now; it shows only after the reload.
    public func setNextStartNetworkMode(_ mode: NetworkMode) async {
        guard canSetNextNetwork, !isBusy, mode != policy?.nextStartNetworkMode else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.setNetworkMode(runId: runId, mode: mode)
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            return
        }
        await reload()
    }

    /// Saves the agent's permission mode; it shows only after the reload.
    public func setAgentPermissions(_ mode: AgentPermissionMode) async {
        guard canSetPermissions, !isBusy, mode != policy?.agentPermissionMode else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let reply = try await client.setAgentPermissions(runId: runId, mode: mode)
            liveRefusal = reply.liveRefusal
            if let asked = reply.liveAsked {
                permissionModeAsked = asked
                liveAskedLast = asked
                liveNotTaken = nil
            }
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            return
        }
        await reload()
    }

    /// Takes a rule out of the run. Only a rule the daemon marked removable is sent.
    public func remove(ruleId: String) async { await remove(ruleIds: [ruleId]) }

    /// Takes out every rule of a merged row, one after the other. Nothing is sent unless all of
    /// them are removable. On a refusal it stops, shows the daemon's sentence and reads the
    /// policy again, so what was removed before the refusal shows too.
    public func remove(ruleIds: [String]) async {
        let held = canChange ? policy?.rules : policy?.nextStartRules
        guard canChange || canSetNextHosts, !isBusy, !ruleIds.isEmpty,
            ruleIds.allSatisfy({ id in
                held?.first(where: { $0.id == id })?.removable == true
            })
        else { return }
        isBusy = true
        defer { isBusy = false }
        for ruleId in ruleIds {
            do {
                _ = try await client.removeRule(runId: runId, ruleId: ruleId)
            } catch {
                let message = Self.describe(error, fallback: Self.changeFailed)
                await reload()
                errorText = message
                return
            }
        }
        await reload()
    }

    /// Whether the button "Allow all hosts" shows: an allowlist run whose mode can be switched.
    public var canAllowAll: Bool { canSwitchNetwork && policy?.networkMode == .allowlist }

    /// "Allow all hosts" is the switch to open mode, with the same confirmation.
    public func allowAllHosts() { requestNetworkMode(.open) }

    /// The hosts an agent needs to install packages in any common language, the VM's own
    /// Ubuntu packages, and code from GitHub, GitLab and Bitbucket. The button adds them as ordinary rules of the run, one rule per host.
    public static let packageRegistries = [
        // Python
        "pypi.org", "files.pythonhosted.org", "conda.anaconda.org", "repo.anaconda.com",
        // JavaScript and TypeScript
        "registry.npmjs.org", "registry.yarnpkg.com", "repo.yarnpkg.com", "nodejs.org",
        "jsr.io", "npm.jsr.io", "deno.land", "dl.deno.land", "bun.sh",
        // Rust
        "crates.io", "index.crates.io", "static.crates.io", "static.rust-lang.org", "sh.rustup.rs",
        // Go
        "proxy.golang.org", "sum.golang.org", "go.dev", "dl.google.com", "gopkg.in",
        // Ruby
        "rubygems.org", "index.rubygems.org",
        // PHP
        "packagist.org", "repo.packagist.org", "getcomposer.org",
        // Java and Kotlin
        "repo.maven.apache.org", "repo1.maven.org", "plugins.gradle.org", "services.gradle.org",
        "downloads.gradle.org",
        // .NET
        "api.nuget.org", "globalcdn.nuget.org", "builds.dotnet.microsoft.com", "dot.net",
        // Dart, Elixir, Haskell, Swift, R, Perl
        "pub.dev", "storage.googleapis.com", "hex.pm", "repo.hex.pm", "builds.hex.pm",
        "hackage.haskell.org", "downloads.haskell.org", "download.swift.org",
        "cloud.r-project.org", "cran.r-project.org", "cpan.metacpan.org",
        // The VM's own packages (Ubuntu 24.04)
        "archive.ubuntu.com", "security.ubuntu.com", "ports.ubuntu.com", "ppa.launchpadcontent.net",
        // GitHub
        "github.com", "api.github.com", "codeload.github.com", "*.githubusercontent.com",
        "ghcr.io",
        // GitLab and Bitbucket
        "gitlab.com", "registry.gitlab.com", "bitbucket.org", "api.bitbucket.org",
    ]

    /// The registries the run does not allow yet, in the order of `packageRegistries`.
    public var missingRegistries: [String] {
        let ids = Set(policy?.rules.map(\.id) ?? [])
        return Self.packageRegistries.filter { !ids.contains(Self.ruleId(forHost: $0)) }
    }

    /// Whether the button "Allow package registries" shows: an allowlist run that can change
    /// and lacks at least one of them.
    public var canAllowRegistries: Bool {
        canChange && policy?.networkMode == .allowlist && !missingRegistries.isEmpty
    }

    /// Adds every missing registry, one rule each. The first refusal stops the rest and shows.
    public func allowPackageRegistries() async {
        guard canAllowRegistries, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        for host in missingRegistries {
            do {
                _ = try await client.addHost(
                    runId: runId, ruleId: Self.ruleId(forHost: host), host: host)
            } catch {
                await reload()
                errorText = Self.describe(error, fallback: Self.changeFailed)
                return
            }
        }
        await reload()
    }

    private func reload() async {
        do {
            policy = try await client.runPolicy(runId: runId)
            errorText = nil
        } catch {
            errorText = Self.refreshFailed
        }
    }

    private static func describe(_ error: Error, fallback: String) -> String {
        if let e = error as? AviaryError, !e.message.isEmpty {
            return EventRows.safe(e.message, limit: 240)
        }
        return fallback
    }
}
