import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryRemote
import AviaryRuns
import AviaryTelemetry
import Foundation
import Synchronization

/// The questions of the runs on clusters. Those of a program go to the core with the answer. A
/// signature is asked and answered here, and the core only hears that it was made.
final class ClusterQuestions: Sendable {
    /// What a question of a core is called here. An id of the cluster is never handed on.
    private struct Names {
        var here: [String: String] = [:]
        var seen: Set<String> = []
    }

    private let book: AccessRequests
    private let waker: AppWaker
    private let names = Mutex<[String: Names]>([:])

    init(clock: any TelemetryClock, waker: AppWaker) {
        book = AccessRequests(clock: clock)
        self.waker = waker
    }

    private struct Given: Decodable {
        struct One: Decodable {
            var id, kind, target, raisedAt: String
            var reason: String?
            var answers: [String]

            enum CodingKeys: String, CodingKey {
                case id, kind, target, reason, answers
                case raisedAt = "raised_at"
            }
        }
        var accessRequests: [One]

        enum CodingKeys: String, CodingKey {
            case accessRequests = "access_requests"
        }
    }

    /// The open questions of a run, those of the program as the core gave them last.
    func open(_ run: ClusterRun, _ now: ClusterRuns.Live) -> [AccessRequest] {
        waker.listed()
        return fromCore(run, now).map(\.request) + book.open(run: run.id)
    }

    private func fromCore(_ run: ClusterRun, _ now: ClusterRuns.Live)
        -> [(id: String, request: AccessRequest)]
    {
        guard !run.isEnded,
            let given = try? JSONDecoder().decode(Given.self, from: now.questions).accessRequests
        else { return [] }
        return given.prefix(AccessRequests.maxOpenPerRun).compactMap { one in
            guard let kind = AccessRequestKind(rawValue: one.kind),
                kind == .host || kind == .port || kind == .root, !one.answers.isEmpty,
                let target = AccessRequest.cleanReason(one.target)
            else { return nil }
            let id = names.withLock { all in
                let known = all[run.id, default: Names()].here[one.id]
                let id = known ?? UUID().uuidString.lowercased()
                all[run.id, default: Names()].here[one.id] = id
                return id
            }
            var request = AccessRequest(
                id: id, runId: run.id, kind: kind, target: target,
                reason: AccessRequest.cleanReason(one.reason), source: .agent,
                raisedAt: (try? Date(one.raisedAt, strategy: .iso8601))?.epochMicroseconds
                    ?? run.createdAt)
            request.policyAnswers = one.answers.compactMap(AccessAnswer.init(rawValue:))
            return (one.id, request)
        }
    }

    /// Wakes the app for a question of a program that nobody saw yet.
    func changed(_ run: ClusterRun, _ now: ClusterRuns.Live) {
        let ids = fromCore(run, now).map(\.id)
        let new = names.withLock { all in
            let fresh = ids.contains { !all[run.id, default: Names()].seen.contains($0) }
            all[run.id, default: Names()].seen = Set(ids)
            return fresh
        }
        if new { waker.raised() }
    }

    func answer(
        _ run: ClusterRun, _ runs: ClusterRuns, id: String, answer: AccessAnswer
    ) async throws(AviaryError) -> AccessRequest? {
        if let asked = book.open(run: run.id).first(where: { $0.id == id }) {
            guard asked.answers.contains(answer) else {
                throw AccessRule.notOffered(answer, for: asked)
            }
            return book.answer(run: run.id, id: id, answer)
        }
        guard
            let (theirs, asked) = fromCore(run, await runs.now(run.id)).first(where: {
                $0.request.id == id
            })
        else { return nil }
        guard asked.answers.contains(answer) else {
            throw AccessRule.notOffered(answer, for: asked)
        }
        try await runs.answer(run.id, request: theirs, answer: answer)
        return asked
    }

    /// Asks the person for one signature. A task that is cancelled takes the question back.
    func ask(_ run: ClusterRun, _ question: ClusterSignQuestion, _ facts: RunPolicyFacts) async
        -> AccessAnswer?
    {
        let host = question.host ?? "git"
        let request = AccessRequest(
            id: UUID().uuidString.lowercased(), runId: run.id, kind: .ssh,
            target: AccessRequest.cleanReason(Self.target(question)) ?? question.key,
            reason: AccessRequest.cleanReason(Self.reason(question)), source: .agent,
            raisedAt: Date().epochMicroseconds)
        var facts = facts
        if question.onceOnly {
            facts.allowedAnswers = (facts.allowedAnswers ?? [.deny, .once]).filter {
                $0 != .session
            }
        }
        guard !Task.isCancelled,
            case .open(let kept) = book.raiseSSH(
                request, fingerprint: question.key, host: host, policy: facts)
        else { return nil }
        waker.raised()
        let answer = await book.wait(run: run.id, id: kept.id)
        if Task.isCancelled {
            _ = book.withdraw(run: run.id, id: kept.id)
            return nil
        }
        return answer
    }

    static func target(_ question: ClusterSignQuestion) -> String {
        if question.git { return "a signature on a commit or tag" }
        return (question.user.map { $0 + "@" } ?? "") + (question.host ?? "a server")
    }

    /// Says what is known about the server, since its name is the word of the cluster until its key was compared.
    static func reason(_ question: ClusterSignQuestion) -> String {
        if question.git { return "Key \(question.key)" }
        var text = "Key \(question.key)"
        if let key = question.hostKey { text += ", server key \(key)" }
        if question.hostElsewhere {
            text +=
                ". This Mac knows this server key under another name: the sign-in can be for that server"
        } else if !question.hostChecked {
            text +=
                ". This Mac does not know this server, so its name is only what the cluster says"
        }
        return text
    }

    func end(_ run: String) {
        _ = book.end(run: run)
        names.withLock { $0[run] = nil }
    }
}

/// What the line of a run needs of this Mac.
struct LiveClusterLineParts: ClusterLineParts {
    let questions: ClusterQuestions
    let facts: @Sendable (ClusterRun) -> RunPolicyFacts
    let sshAgent: any SSHAgentClient
    let credentials: @Sendable (_ agent: String) -> [RunAgentCredential]?
    let keychain: HostKeychainLinks
    let files: RunHostFile.Reader

    func known(host: String, key: Data) async -> String? {
        await KnownServers.look(host: host, key: key)
    }

    func ask(run: ClusterRun, _ question: ClusterSignQuestion) async -> AccessAnswer? {
        await questions.ask(run, question, facts(run))
    }

    func agent(_ message: Data, key: Data) async -> Data? {
        // ClusterLine hands on only messages about this one key, after the person's answer.
        guard let reply = try? await sshAgent.exchange([UInt8](message), limit: .seconds(60)) else {
            return nil
        }
        return Data(reply)
    }

    func signIn(agent: String, slot: String, choice: String) async -> ClusterSignIn? {
        guard let credential = credentials(agent)?.first(where: { $0.slot == slot }),
            let way = credential.choices.first(where: { $0.id == choice })
        else { return nil }
        if let file = way.fileSource {
            guard let token = try? files.read(file.item, tokenPrefix: file.tokenPrefix) else {
                return nil
            }
            return ClusterSignIn(token: Self.text(token.secret), account: token.account.accountId)
        }
        guard let link = way.linkSource,
            let token = try? keychain.read(
                link.source, tokenPrefix: link.tokenPrefix,
                slot: RunSignIn.slot(of: credential, way: choice), mode: .withoutPrompt)
        else { return nil }
        return ClusterSignIn(token: Self.text(token.secret))
    }

    private static func text(_ secret: Secret) -> String {
        secret.withBytes { String(decoding: $0, as: UTF8.self) }
    }
}

extension KeychainPlaceKeyStore: PlaceKeyStore {}
