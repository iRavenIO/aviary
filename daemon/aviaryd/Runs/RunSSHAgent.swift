import AviaryGateway
import AviaryKit
import Foundation

// The relay of one run between the agent socket in the VM and the Mac's SSH
// agent. Everything from the VM is untrusted. The rule of every branch: when in doubt, no
// signature.

/// What the person is asked before a signature.
public struct SSHSignQuestion: Sendable, Equatable {
    /// The key's comment on the Mac, cleaned, or the fingerprint.
    public var target: String
    public var reason: String
    public var fingerprint: String
    /// The one host the reason names.
    public var host: String
}

/// Signatures made for one key and host, for the run's events.
public struct SSHSigned: Sendable, Equatable {
    public var host: String
    public var fingerprint: String
    /// Under a session answer; false for one "once".
    public var session: Bool
    /// The signatures this entry stands for.
    public var count: Int
}

/// How a question ended.
public enum SSHSignVerdict: Sendable, Equatable {
    case once
    case session
    /// The person said no.
    case denied
    /// Nobody answered, or the question could not be asked.
    case unanswered
}

/// What the relay of a run uses from the daemon.
public struct SSHRelayParts: Sendable {
    public var agent: any SSHAgentClient
    /// The SSH streams open now whose server av-proxy saw prove its host key.
    public var openSessions: @Sendable () -> [GatewaySSHSession]
    public var ask: @Sendable (SSHSignQuestion) async -> SSHSignVerdict
    /// False when the run's network mode or policy no longer allows a signature. Read before
    /// each signature, one covered by an earlier answer too.
    public var maySign: @Sendable () async -> Bool
    public var log: @Sendable (String) -> Void
    public var sleep: @Sendable (Duration) async throws -> Void
    /// Writes the run's event of signatures made.
    public var signed: @Sendable (SSHSigned) async -> Void = { _ in }
    public var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
}

public actor RunSSHAgent {
    public static let noAgentMessage =
        "No SSH agent is running on this Mac. Load a key with `ssh-add` and try again."
    /// The guest gives up after 120 s.
    static let requestLimit: Duration = .seconds(110)
    static let listLimit: Duration = .seconds(10)
    static let signLimit: Duration = .seconds(60)
    /// The wait for the stream of the host: the two channels are not ordered.
    static let streamPause: Duration = .milliseconds(100)
    static let streamPolls = 20
    static let maxWaiting = 4
    static let maxPending = 8
    /// One log line and one event per key, host and answer in this time.
    static let repeatWindow: Duration = .seconds(60)
    static let maxLogKeys = 512
    static let noMatchMessage = "ssh key not used: no open SSH connection matches"

    private struct Key {
        var comment: [UInt8]
        var fingerprint: String
    }

    private struct Grant: Equatable {
        var fingerprint: String
        var user: String
        var host: String
    }

    private struct Place: Hashable {
        var fingerprint: String
        var host: String
        var answer: String
    }

    /// When a line or event was last written, and how many were left out since.
    private struct Repeat {
        var at: ContinuousClock.Instant
        var leftOut = 0
        var session = false
    }

    private struct Pending {
        var reply: CheckedContinuation<[UInt8]?, Never>
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    private let parts: SSHRelayParts
    /// The keys of the last list given to the run, by blob.
    private var keys: [[UInt8]: Key] = [:]
    private var grants: [Grant] = []
    private var refused: [(fingerprint: String, host: String)] = []
    private var lineRepeats: [Place: Repeat] = [:]
    private var eventRepeats: [Place: Repeat] = [:]
    private var saidNoMatch = false
    private var saidNoAgent = false
    private var ended = false
    private var pending: [Int: Pending] = [:]
    private var nextNumber = 0
    private var asking = false
    private var queue: [(number: Int, turn: CheckedContinuation<Bool, Never>)] = []
    private var nextTurn = 0

    init(parts: SSHRelayParts) {
        self.parts = parts
    }

    /// The reply to one agent message of the guest; nil is failure.
    public func handle(_ message: [UInt8]) async -> [UInt8]? {
        guard !ended, pending.count < Self.maxPending else { return nil }
        let number = nextNumber
        nextNumber += 1
        return await withCheckedContinuation { continuation in
            pending[number] = Pending(reply: continuation)
            pending[number]?.work = Task {
                let reply = await self.process(message)
                self.finish(number, reply)
            }
            let sleep = parts.sleep
            pending[number]?.timer = Task {
                do { try await sleep(Self.requestLimit) } catch { return }
                self.finish(number, nil)
            }
        }
    }

    /// The run's end: every request fails and nothing is signed after it.
    public func end() async {
        ended = true
        for number in Array(pending.keys) { finish(number, nil) }
        // What was counted and not yet written.
        for (place, last) in lineRepeats where last.leftOut > 0 {
            write(place, leftOut: last.leftOut)
        }
        lineRepeats = [:]
        let owed = eventRepeats.filter { $0.value.leftOut > 0 }
        eventRepeats = [:]
        for (place, last) in owed {
            await parts.signed(
                SSHSigned(
                    host: place.host, fingerprint: place.fingerprint, session: last.session,
                    count: last.leftOut))
        }
    }

    private func finish(_ number: Int, _ reply: [UInt8]?) {
        guard let done = pending.removeValue(forKey: number) else { return }
        done.work?.cancel()
        done.timer?.cancel()
        done.reply.resume(returning: reply)
    }

    private var stopped: Bool { ended || Task.isCancelled }

    private func process(_ message: [UInt8]) async -> [UInt8]? {
        guard !stopped else { return nil }
        if SSHAgentWire.isListRequest(message) { return await list() }
        guard let request = SSHAgentWire.parseSignRequest(message) else { return nil }
        return await sign(request)
    }

    // MARK: List

    private func list() async -> [UInt8]? {
        var identities: [SSHAgentWire.Identity] = []
        do {
            let reply = try await parts.agent.exchange(
                [SSHAgentWire.requestIdentities], limit: Self.listLimit)
            if let parsed = SSHAgentWire.parseIdentities(reply) {
                identities = parsed
            } else {
                noAgent()
            }
        } catch {
            noAgent()
        }
        guard !stopped else { return nil }
        keys = [:]
        // A comment often holds an e-mail address, and ssh does not need it.
        var shown: [SSHAgentWire.Identity] = []
        for identity in identities {
            keys[identity.blob] = Key(
                comment: identity.comment,
                fingerprint: SSHAgentWire.fingerprint(identity.blob))
            shown.append(
                .init(blob: identity.blob, comment: Array("key-\(shown.count + 1)".utf8)))
        }
        return SSHAgentWire.identitiesMessage(shown)
    }

    private func noAgent() {
        guard !saidNoAgent, !stopped else { return }
        saidNoAgent = true
        parts.log(Self.noAgentMessage)
    }

    // MARK: Sign

    private func sign(_ request: SSHAgentWire.SignRequest) async -> [UInt8]? {
        guard let key = keys[request.blob],
            let signIn = SSHAgentWire.signIn(
                data: request.data, blob: request.blob, flags: request.flags)
        else { return nil }
        // The record of the stream and this request travel on channels that are not ordered.
        var found = proven(signIn)
        var polls = 0
        while found == nil, polls < Self.streamPolls {
            polls += 1
            do { try await parts.sleep(Self.streamPause) } catch { return nil }
            found = proven(signIn)
        }
        guard !stopped else { return nil }
        guard let stream = found else {
            if !saidNoMatch {
                saidNoMatch = true
                parts.log(Self.noMatchMessage)
            }
            return nil
        }
        let user = signIn.user
        let host = stream.name

        if let answer = settled(key.fingerprint, user, host) {
            return answer ? await signNow(request, key, stream, session: true) : nil
        }
        guard await takeTurn() else { return nil }
        defer { passTurn() }
        // An answer given while this request waited may cover it.
        guard proven(signIn) == stream, !stopped else { return nil }
        if let answer = settled(key.fingerprint, user, host) {
            return answer ? await signNow(request, key, stream, session: true) : nil
        }
        guard let question = question(key, user, host) else {
            log(key.fingerprint, host, "refused, too long to show")
            return nil
        }
        let verdict = await parts.ask(question)
        guard !ended else { return nil }
        switch verdict {
        case .unanswered:
            log(key.fingerprint, host, "no answer")
            return nil
        case .denied:
            refused.append((key.fingerprint, host))
            log(key.fingerprint, host, "denied")
            return nil
        case .session:
            grants.append(Grant(fingerprint: key.fingerprint, user: user, host: host))
        case .once:
            break
        }
        guard !stopped else { return nil }
        guard proven(signIn) == stream else {
            log(key.fingerprint, host, "refused, the connection ended")
            return nil
        }
        return await signNow(request, key, stream, session: verdict == .session)
    }

    /// The one open stream whose server signed this session id; nil when none or several did,
    /// or the request names another host key.
    private func proven(_ signIn: SSHAgentWire.SignIn) -> GatewaySSHSession? {
        let matches = parts.openSessions().filter {
            SSHSessionProof.verifies(
                sessionID: signIn.sessionID, hostKey: $0.hostKey, signature: $0.signature)
        }
        guard matches.count == 1, let stream = matches.first,
            signIn.hostKey == nil || signIn.hostKey == stream.hostKey
        else { return nil }
        return stream
    }

    /// True: covered by a session answer. False: refused before. Nil: the person must be asked.
    private func settled(_ fingerprint: String, _ user: String, _ host: String) -> Bool? {
        if refused.contains(where: { $0.fingerprint == fingerprint && $0.host == host }) {
            log(fingerprint, host, "denied")
            return false
        }
        if grants.contains(Grant(fingerprint: fingerprint, user: user, host: host)) {
            return true
        }
        return nil
    }

    private func signNow(
        _ request: SSHAgentWire.SignRequest, _ key: Key, _ stream: GatewaySSHSession,
        session: Bool
    ) async -> [UInt8]? {
        let answer = session ? "session" : "once"
        guard await parts.maySign(), !stopped else { return nil }
        let reply = try? await parts.agent.exchange(
            SSHAgentWire.signRequestMessage(request), limit: Self.signLimit)
        guard !stopped else { return nil }
        guard let reply, SSHAgentWire.isSignResponse(reply) else {
            log(key.fingerprint, stream.name, "\(answer), the Mac's agent did not sign")
            return nil
        }
        // The same stream must still be open when the signature leaves the Mac.
        guard parts.openSessions().contains(stream) else {
            log(key.fingerprint, stream.name, "refused, the connection ended")
            return nil
        }
        log(key.fingerprint, stream.name, "signed, \(answer)")
        await record(key.fingerprint, stream.name, session: session)
        return reply
    }

    /// Nil when the reason does not fit its bound.
    private func question(_ key: Key, _ user: String, _ host: String) -> SSHSignQuestion? {
        var reason = "\(host) (\(key.fingerprint))"
        if user != "git" { reason += ", user \(user)" }
        guard reason.utf8.count <= AccessRequest.maxReasonBytes else { return nil }
        return SSHSignQuestion(
            target: Self.target(comment: key.comment, fingerprint: key.fingerprint),
            reason: reason, fingerprint: key.fingerprint, host: host)
    }

    /// The comment cleaned and cut to the target's bound without splitting a character.
    static func target(comment: [UInt8], fingerprint: String) -> String {
        guard let cleaned = AccessRequest.cleanReason(utf8: comment) else { return fingerprint }
        var out = String.UnicodeScalarView()
        var bytes = 0
        for scalar in cleaned.unicodeScalars {
            bytes += String(scalar).utf8.count
            if bytes > AccessRequest.maxSSHTargetBytes { break }
            out.append(scalar)
        }
        let target = String(out).trimmingCharacters(in: .whitespaces)
        return target.isEmpty ? fingerprint : target
    }

    /// One line per key, host and answer in `repeatWindow`; the next one says how many were
    /// left out. The VM can repeat a request far faster than the log may grow.
    private func log(_ fingerprint: String, _ host: String, _ answer: String) {
        let place = Place(fingerprint: fingerprint, host: host, answer: answer)
        let now = parts.now()
        if let last = lineRepeats[place], last.at.duration(to: now) < Self.repeatWindow {
            lineRepeats[place]?.leftOut += 1
            return
        }
        guard lineRepeats[place] != nil || lineRepeats.count < Self.maxLogKeys else { return }
        write(place, leftOut: lineRepeats[place]?.leftOut ?? 0)
        lineRepeats[place] = Repeat(at: now)
    }

    private func write(_ place: Place, leftOut: Int) {
        let more = leftOut > 0 ? " (\(leftOut) more left out)" : ""
        parts.log("ssh key \(place.fingerprint) host \(place.host): \(place.answer)\(more)")
    }

    /// The run's event of a signature: at most one per key and host in `repeatWindow`, with
    /// the count. Places are bounded by the answers the person gave.
    private func record(_ fingerprint: String, _ host: String, session: Bool) async {
        let place = Place(fingerprint: fingerprint, host: host, answer: "")
        let now = parts.now()
        if let last = eventRepeats[place], last.at.duration(to: now) < Self.repeatWindow {
            eventRepeats[place]?.leftOut += 1
            eventRepeats[place]?.session = session
            return
        }
        let count = (eventRepeats[place]?.leftOut ?? 0) + 1
        eventRepeats[place] = Repeat(at: now)
        await parts.signed(
            SSHSigned(host: host, fingerprint: fingerprint, session: session, count: count))
    }

    // MARK: One question at a time

    private func takeTurn() async -> Bool {
        guard !stopped else { return false }
        if !asking {
            asking = true
            return true
        }
        guard queue.count < Self.maxWaiting else { return false }
        let number = nextTurn
        nextTurn += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    queue.append((number, continuation))
                }
            }
        } onCancel: {
            Task { await self.leave(number) }
        }
    }

    private func leave(_ number: Int) {
        guard let index = queue.firstIndex(where: { $0.number == number }) else { return }
        queue.remove(at: index).turn.resume(returning: false)
    }

    private func passTurn() {
        if queue.isEmpty {
            asking = false
        } else {
            queue.removeFirst().turn.resume(returning: true)
        }
    }

    /// The requests that wait for their turn to ask. For tests.
    var waitingCount: Int { queue.count }
}
