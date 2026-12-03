import AviaryKit
import Foundation
import Observation

/// The three calls of the Session settings part (M5 rulings E31, E32, E34).
public protocol RunPolicyClient: Sendable {
    func runPolicy(runId: String) async throws -> RunPolicyReply
    /// Adds an allowed host to a live run (`allowRule`).
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply
}

/// The wording of the part, as plain text.
public enum SessionSettingsText {
    public static let networkFixed = "Fixed for this run"

    public static func networkMode(_ mode: NetworkMode) -> String {
        switch mode {
        case .allowlist: "Allowlist"
        case .open: "Open"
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
            SessionLine(key: "Network", value: networkMode(policy.networkMode)),
            SessionLine(key: "Files", value: filesystemMode(policy.filesystemMode)),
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
                key: "Agent permission prompts",
                value: policy.agentSkipsPermissions ? "Skipped" : "Asked"))
        return out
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
    public private(set) var errorText: String?
    public private(set) var isBusy = false
    /// The text of the host field.
    public var hostInput = ""

    public static let loadFailed = "The session settings could not be read."
    public static let changeFailed = "The change could not be made."
    public static let refreshFailed = "The change was made, but the list could not be refreshed."

    @ObservationIgnored private let client: any RunPolicyClient
    @ObservationIgnored public let runId: String
    @ObservationIgnored private var loading = false

    public init(client: any RunPolicyClient, runId: String) {
        self.client = client
        self.runId = runId
    }

    /// Controls show only while the daemon says the numbers come from a live run.
    public var canChange: Bool { policy?.live == true }

    /// The host the person typed, or the reason it cannot be sent.
    public enum HostCheck: Equatable, Sendable {
        case valid(String)
        case invalid(String)
    }

    /// Checks a host before it is sent: not empty, no spaces, no scheme, no path. A leading
    /// `*.` is allowed (spec 10.4). The result is in lower case.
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
        guard canChange, !isBusy else { return }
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

    /// Takes a rule out of the run. Only a rule the daemon marked removable is sent.
    public func remove(ruleId: String) async {
        guard canChange, !isBusy,
            policy?.rules.first(where: { $0.id == ruleId })?.removable == true
        else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.removeRule(runId: runId, ruleId: ruleId)
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            return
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
