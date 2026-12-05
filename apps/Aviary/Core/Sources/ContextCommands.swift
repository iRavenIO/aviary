import AviaryKit
import Foundation
import Observation

/// The agent's own compact and clear commands (rulings X6, X7, amendment C45), read from the
/// agent definition's `context` block. The app never has a fixed command of its own: an agent
/// whose definition names none gets no button.
public struct ContextAgentCommands: Sendable, Equatable {
    public let compact: String?
    public let clear: String?

    public init(compact: String? = nil, clear: String? = nil) {
        self.compact = compact.flatMap { Self.isPromptCommand($0) ? $0 : nil }
        self.clear = clear.flatMap { Self.isPromptCommand($0) ? $0 : nil }
    }

    public static let none = ContextAgentCommands()

    /// The daemon's rule for these keys: "/" and a plain command name, 2 to 32 bytes, of
    /// letters, digits, "-" and "_". Nothing else is ever typed.
    public static func isPromptCommand(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (2...32).contains(bytes.count), bytes[0] == UInt8(ascii: "/") else { return false }
        return bytes.dropFirst().allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                true
            default: false
            }
        }
    }

    /// The commands of one definition when its `id` is `agentId`; nil for another agent or a
    /// file that is not a definition.
    public static func read(definition data: Data, agentId: String) -> ContextAgentCommands? {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            top["id"] as? String == agentId
        else { return nil }
        let context = top["context"] as? [String: Any]
        return ContextAgentCommands(
            compact: context?["compactCommand"] as? String,
            clear: context?["clearCommand"] as? String)
    }

    /// The commands of `agentId` from the definitions in `folder`; `none` when no definition
    /// there has that id.
    public static func read(agentId: String, in folder: URL) -> ContextAgentCommands {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                let commands = read(definition: data, agentId: agentId)
            else { continue }
            return commands
        }
        return .none
    }

    /// The commands of `agentId` from the definitions in the app's bundle
    /// (`Contents/Resources/agents`, as `AgentModelCatalog` reads them).
    public static func bundled(agentId: String) -> ContextAgentCommands {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("agents") else {
            return .none
        }
        return read(agentId: agentId, in: folder)
    }
}

/// Whether the agent's turn has ended, from the trace. It fails closed (review M2): the class
/// and the side flag of a request are the agent's own word (amendment C44), so no event is
/// skipped because of them.
public enum ContextTurn {
    /// True only when the newest `context` event of any class is a main request that stopped
    /// with `end_turn`, and no `user` event and no host lifecycle event (a pause, a resume or a
    /// new start) comes after it. False with no request yet. A side call or a subagent request
    /// after the end keeps the turn open until the next main request ends.
    public static func ended(events: [Event]) -> Bool {
        var newestContext: Event?
        var newestOther = Int.min
        for event in events {
            switch event.kind {
            case .context:
                if newestContext.map({ event.id > $0.id }) ?? true { newestContext = event }
            case .user:
                newestOther = max(newestOther, event.id)
            case .lifecycle where event.trust == .host:
                newestOther = max(newestOther, event.id)
            default: continue
            }
        }
        guard let newest = newestContext, newest.id > newestOther,
            ContextLane.of(newest) == .main, !SessionUse.isSide(newest)
        else { return false }
        return EventRows.textAttr(newest, TraceKeys.stopReason) == "end_turn"
    }
}

/// The state of "Compact now" or "Clear".
public enum ContextCommandButton: Sendable, Equatable {
    /// The agent's definition names no command: no button.
    case hidden
    /// Drawn but off, with the reason.
    case disabled(String)
    case enabled
}

public enum ContextCommandText {
    public static let compact = "Compact now"
    public static let clear = "Clear"
    public static let notRunning = "The run is not running."
    public static let standby = "The run is on standby. Wake it in the Terminal tab first."
    public static let working = "The agent is working. Wait for the end of its turn."
    public static let noRequest = "The agent has not made a request yet."
    public static let noDaemon = "The daemon is not reachable."
    public static let clearTitle = "Clear the agent's conversation?"
    public static func clearMessage(_ command: String) -> String {
        "Aviary types \(command) into the agent's terminal. The agent starts again with an empty "
            + "conversation; what it was told so far is no longer in its context."
    }
    public static func compactHelp(_ command: String) -> String {
        "Types \(command) into the agent's terminal, with Enter."
    }
    public static let notTyped =
        "Nothing was typed: the run is not running, or the agent's turn has not ended."
    public static func typed(_ command: String) -> String {
        "\(command) typed into the agent's terminal."
    }
}

extension ContextCommandButton {
    /// On only while the run is Running and the agent's turn has ended (ruling X6).
    public static func state(
        command: String?, runState: RunState, turnEnded: Bool, hasRequest: Bool,
        canType: Bool
    ) -> ContextCommandButton {
        guard command != nil else { return .hidden }
        guard canType else { return .disabled(ContextCommandText.noDaemon) }
        switch runState {
        case .running: break
        case .paused: return .disabled(ContextCommandText.standby)
        default: return .disabled(ContextCommandText.notRunning)
        }
        guard hasRequest else { return .disabled(ContextCommandText.noRequest) }
        guard turnEnded else { return .disabled(ContextCommandText.working) }
        return .enabled
    }

    /// The Apply button of a suggestion (review H1): one whose action is `compactNow` has the
    /// state of "Compact now"; any other action is on.
    public static func apply(_ action: ContextAdviceAction?, compact: ContextCommandButton)
        -> ContextCommandButton
    {
        switch action {
        case nil: .hidden
        case .compactNow: compact
        case .setContextSize: .enabled
        }
    }
}

/// A command for the agent's terminal of one run. The Terminal tab hands in how it types; a
/// command asked for while no terminal is attached waits for it (the page opens the Terminal
/// tab). The gate `canType` (the run is Running and the agent's turn has ended) is asked in
/// `request`, again in `connect`, and just before the text goes (review H1, M1); a waiting
/// command is dropped when it says no, and after `pendingLifetime`.
@MainActor @Observable
public final class RunAgentTyping {
    /// Spec is silent: how long a command waits for the terminal.
    public static let pendingLifetime: TimeInterval = 5

    public let runId: String
    /// True while a command may be typed. The page sets it from the run's state and its newest
    /// events; until then nothing is typed.
    @ObservationIgnored public var canType: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    private var pending: (command: String, since: Date)?
    @ObservationIgnored private var sender: (@MainActor (String) -> Void)?
    @ObservationIgnored private var token: UUID?
    /// The line after a command was typed or refused.
    public private(set) var lastTyped: String?

    public init(
        runId: String, canType: @escaping @MainActor () -> Bool = { false },
        now: @escaping () -> Date = Date.init
    ) {
        self.runId = runId
        self.canType = canType
        self.now = now
    }

    /// The command that waits for the terminal, or nil.
    public var pendingCommand: String? {
        guard let pending, now().timeIntervalSince(pending.since) <= Self.pendingLifetime else {
            return nil
        }
        return pending.command
    }

    /// Types `command` now, or keeps it for the terminal. Only a command of the agent's
    /// definition form is taken, and only while `canType` says yes; a second waits in place of
    /// the first. False when the command was refused.
    @discardableResult
    public func request(_ command: String) -> Bool {
        guard ContextAgentCommands.isPromptCommand(command) else { return false }
        guard canType() else {
            pending = nil
            lastTyped = ContextCommandText.notTyped
            return false
        }
        if sender != nil {
            return send(command)
        }
        pending = (command, now())
        return true
    }

    /// The terminal of run `runId` hands in how it types a command, with Enter. A waiting
    /// command is typed now if the gate still says yes. A terminal of another run gets nothing.
    @discardableResult
    public func connect(runId: String, sender: @escaping @MainActor (String) -> Void) -> UUID? {
        guard runId == self.runId else { return nil }
        let token = UUID()
        self.sender = sender
        self.token = token
        let command = pendingCommand
        pending = nil
        if let command { send(command) }
        return token
    }

    public func disconnect(_ token: UUID) {
        guard self.token == token else { return }
        sender = nil
        self.token = nil
    }

    /// Drops a waiting command: the run left Running, the turn reopened, or the person left
    /// the run.
    public func dropPending() { pending = nil }

    /// The gate is asked once more just before the text goes.
    @discardableResult
    private func send(_ command: String) -> Bool {
        guard let sender, canType() else {
            pending = nil
            lastTyped = ContextCommandText.notTyped
            return false
        }
        sender(command)
        lastTyped = ContextCommandText.typed(command)
        return true
    }
}

// MARK: Typed by the daemon (amendment C47, protocol 20)

/// `typeContextCommand` of protocol 20: the daemon types the agent's own compact or clear
/// command and checks the gate again before it types. Tests use a fake.
public protocol ContextCommandClient: Sendable {
    func typeContextCommand(_ request: TypeContextCommandRequest) async throws
        -> TypeContextCommandReply
}

extension ContextCommandText {
    public static let sendFailed = "The daemon could not be asked to type the command."
}

/// "Compact now" and "Clear" of the Context tab: the app asks the daemon to type the command
/// and never types it itself. The reply's reason shows when nothing was typed.
@MainActor @Observable
public final class ContextCommandSender {
    public let runId: String
    @ObservationIgnored private let client: any ContextCommandClient
    /// True while a request is out; the buttons are off meanwhile.
    public private(set) var sending = false
    /// The line after a command was typed or refused.
    public private(set) var lastTyped: String?

    public init(runId: String, client: any ContextCommandClient) {
        self.runId = runId
        self.client = client
    }

    /// Asks the daemon to type `command`; `shown` is the agent's command text for the line
    /// after. True when the daemon typed it.
    @discardableResult
    public func send(_ command: ContextCommand, shown: String) async -> Bool {
        guard !sending else { return false }
        sending = true
        defer { sending = false }
        do {
            let reply = try await client.typeContextCommand(
                TypeContextCommandRequest(runId: runId, command: command))
            lastTyped = Self.line(reply, shown: shown)
            return reply.typed
        } catch {
            if let e = error as? AviaryError, !e.message.isEmpty {
                lastTyped = EventRows.safe(e.message, limit: 240)
            } else {
                lastTyped = ContextCommandText.sendFailed
            }
            return false
        }
    }

    /// The line for a reply: typed, the daemon's reason, or the general reason.
    public static func line(_ reply: TypeContextCommandReply, shown: String) -> String {
        if reply.typed { return ContextCommandText.typed(shown) }
        let reason = EventRows.safe(reply.reason ?? "", limit: 240)
        return reason.isEmpty
            ? ContextCommandText.notTyped : "Nothing was typed: \(reason)"
    }
}
