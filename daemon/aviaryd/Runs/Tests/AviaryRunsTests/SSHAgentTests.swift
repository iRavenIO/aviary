import AviaryGateway
import AviaryImages
import AviaryKit
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

private func str(_ text: String) -> [UInt8] { SSHAgentWire.string(Array(text.utf8)) }

private func blob(_ type: String = "ssh-ed25519", _ fill: UInt8 = 1) -> [UInt8] {
    str(type) + SSHAgentWire.string([UInt8](repeating: fill, count: 32))
}

/// The data of an SSH sign-in.
private func signIn(
    _ key: [UInt8], user: String = "git", session: Int = 32, service: String = "ssh-connection",
    method: String = "publickey", flag: UInt8 = 1, algorithm: String = "ssh-ed25519",
    inner: [UInt8]? = nil, tail: [UInt8] = [], sessionID: [UInt8]? = nil
) -> [UInt8] {
    var data =
        SSHAgentWire.string(sessionID ?? [UInt8](repeating: 9, count: session)) + [50]
    data += str(user) + str(service) + str(method) + [flag] + str(algorithm)
    return data + SSHAgentWire.string(inner ?? key) + tail
}

private func signMessage(_ key: [UInt8], data: [UInt8]? = nil, flags: UInt32 = 0) -> [UInt8] {
    SSHAgentWire.signRequestMessage(.init(blob: key, data: data ?? signIn(key), flags: flags))
}

private let listMessage: [UInt8] = [SSHAgentWire.requestIdentities]
private let signed: [UInt8] = [SSHAgentWire.signResponse] + str("signature")

/// Waits until `condition` holds, with no time limit.
private func until(_ condition: () async -> Bool) async {
    while !(await condition()) { await Task.yield() }
}

@Suite struct SSHAgentWireTests {
    private let key = blob()

    @Test func goodSignInsAreRead() {
        #expect(SSHAgentWire.signInUser(data: signIn(key), blob: key, flags: 0) == "git")
        let bound = signIn(
            key, method: "publickey-hostbound-v00@openssh.com", tail: str("host key"))
        #expect(SSHAgentWire.signInUser(data: bound, blob: key, flags: 0) == "git")
        let rsa = blob("ssh-rsa")
        for (flags, name) in [(UInt32(2), "rsa-sha2-256"), (4, "rsa-sha2-512")] {
            let data = signIn(rsa, algorithm: name)
            #expect(SSHAgentWire.signInUser(data: data, blob: rsa, flags: flags) == "git")
        }
    }

    @Test func everythingElseIsNotASignIn() {
        let bad: [[UInt8]] = [
            Array("SSHSIG".utf8) + str("git") + str("") + str("sha512") + str("hash"),
            signIn(key, session: 15), signIn(key, session: 65),
            signIn(key, service: "ssh-userauth"), signIn(key, method: "password"),
            signIn(key, flag: 0), signIn(key, flag: 2), signIn(key, algorithm: "rsa-sha2-256"),
            signIn(key, inner: blob("ssh-ed25519", 2)), signIn(key, tail: [0]),
            signIn(key, user: ""), signIn(key, user: "a b"), signIn(key, user: "a\nb"),
            signIn(key, method: "publickey-hostbound-v00@openssh.com"),
            signIn(key, method: "publickey-hostbound-v00@openssh.com", tail: str("")),
        ]
        for data in bad {
            #expect(SSHAgentWire.signInUser(data: data, blob: key, flags: 0) == nil)
        }
        let rsa = blob("ssh-rsa")
        for flags in [UInt32(0), 1, 3, 6] {
            let data = signIn(rsa, algorithm: "ssh-rsa")
            #expect(SSHAgentWire.signInUser(data: data, blob: rsa, flags: flags) == nil)
        }
        #expect(SSHAgentWire.signInUser(data: signIn(key), blob: key, flags: 2) == nil)
        let odd = blob("ssh-dss")
        let data = signIn(odd, algorithm: "ssh-dss")
        #expect(SSHAgentWire.signInUser(data: data, blob: odd, flags: 0) == nil)
    }

    @Test func messagesAreBounded() {
        let one = SSHAgentWire.Identity(blob: key, comment: Array("c".utf8))
        let none = SSHAgentWire.identitiesMessage([])
        #expect(SSHAgentWire.parseIdentities(none) == [])
        let most = SSHAgentWire.identitiesMessage(Array(repeating: one, count: 64))
        #expect(SSHAgentWire.parseIdentities(most)?.count == 64)
        let over = SSHAgentWire.identitiesMessage(Array(repeating: one, count: 65))
        #expect(SSHAgentWire.parseIdentities(over) == nil)
        #expect(SSHAgentWire.parseIdentities(none + [0]) == nil)
        let huge = SSHAgentWire.Identity(
            blob: [UInt8](repeating: 0, count: 64 * 1024 + 1), comment: [])
        #expect(SSHAgentWire.parseIdentities(SSHAgentWire.identitiesMessage([huge])) == nil)
        #expect(SSHAgentWire.parseSignRequest(signMessage(key) + [0]) == nil)
        #expect(SSHAgentWire.parseSignRequest([13, 0xFF, 0xFF, 0xFF, 0xFF]) == nil)
        #expect(!SSHAgentWire.isListRequest([11, 0]))
        #expect(!SSHAgentWire.isSignResponse([5]))
        #expect(!SSHAgentWire.isSignResponse(signed + [0]))
        #expect(!SSHAgentWire.isSignResponse([14] + str("")))
    }

    @Test func cutAndFlippedMessagesNeverTrap() {
        let messages = [
            signMessage(key), signIn(key),
            SSHAgentWire.identitiesMessage([.init(blob: key, comment: [1, 2])]),
        ]
        for message in messages {
            for length in 0...message.count { read(Array(message.prefix(length))) }
            for index in message.indices {
                for bit in [0x01, 0x80, 0xFF] {
                    var flipped = message
                    flipped[index] ^= UInt8(bit)
                    read(flipped)
                }
            }
        }
        for message in messages.dropLast(2) {
            #expect(SSHAgentWire.parseSignRequest(Array(message.dropLast())) == nil)
        }
    }

    private func read(_ bytes: [UInt8]) {
        _ = SSHAgentWire.parseSignRequest(bytes)
        _ = SSHAgentWire.parseIdentities(bytes)
        _ = SSHAgentWire.signInUser(data: bytes, blob: key, flags: 0)
        _ = SSHAgentWire.keyType(of: bytes)
    }

    @Test func theFingerprintIsOpenSSHs() {
        // SHA-256 of nothing, without padding.
        #expect(
            SSHAgentWire.fingerprint([])
                == "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU")
    }

    @Test func theCommentIsCleanedAndCut() {
        #expect(RunSSHAgent.target(comment: [], fingerprint: "SHA256:x") == "SHA256:x")
        #expect(RunSSHAgent.target(comment: Array("a\nb".utf8), fingerprint: "f") == "a b")
        let long = Array(String(repeating: "é", count: 400).utf8)
        #expect(RunSSHAgent.target(comment: long, fingerprint: "f").utf8.count == 256)
    }
}

private final class FakeAgent: SSHAgentClient {
    enum Mode { case good, missing, hangs, otherType }
    let mode: Mode
    let identities: [SSHAgentWire.Identity]
    private let requests = Mutex<[[UInt8]]>([])
    /// Runs while the agent signs.
    private let whileSigning: @Sendable () -> Void

    init(
        _ identities: [SSHAgentWire.Identity], mode: Mode = .good,
        whileSigning: @escaping @Sendable () -> Void = {}
    ) {
        self.identities = identities
        self.mode = mode
        self.whileSigning = whileSigning
    }

    var isUsable: Bool { mode != .missing }
    var signatures: Int { requests.withLock { $0.filter { $0.first == 13 }.count } }

    func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError) -> [UInt8] {
        requests.withLock { $0.append(message) }
        let failed = AviaryError(.invalidState, message: "no agent")
        if mode == .missing { throw failed }
        if mode == .hangs {
            do { try await Task.sleep(for: .seconds(100_000)) } catch { throw failed }
        }
        if message.first == SSHAgentWire.signRequest { whileSigning() }
        if mode == .otherType { return [SSHAgentWire.failure] }
        return message == listMessage ? SSHAgentWire.identitiesMessage(identities) : signed
    }
}

private final class Person: Sendable {
    private struct State {
        var answers: [SSHSignVerdict]
        var asked: [SSHSignQuestion] = []
        var waiters: [CheckedContinuation<SSHSignVerdict, Never>] = []
        var cancelled = false
    }
    private let state: Mutex<State>

    /// With no answer scripted, a question waits for `give`.
    init(_ answers: [SSHSignVerdict] = []) { state = Mutex(State(answers: answers)) }

    var asked: [SSHSignQuestion] { state.withLock { $0.asked } }

    func ask(_ question: SSHSignQuestion) async -> SSHSignVerdict {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { s -> SSHSignVerdict? in
                    s.asked.append(question)
                    if !s.answers.isEmpty { return s.answers.removeFirst() }
                    if s.cancelled { return .unanswered }
                    s.waiters.append(continuation)
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiters = state.withLock { s in
                s.cancelled = true
                defer { s.waiters = [] }
                return s.waiters
            }
            for waiter in waiters { waiter.resume(returning: .unanswered) }
        }
    }

    func give(_ verdict: SSHSignVerdict) {
        state.withLock { $0.waiters.isEmpty ? nil : $0.waiters.removeFirst() }?
            .resume(returning: verdict)
    }
}

/// A server with a key of its own, made for one test run, and the connection to it.
private struct Server: Sendable {
    var hostKey: [UInt8]
    var sessionID: [UInt8]
    var stream: GatewaySSHSession

    init(_ name: String, id: UInt64) {
        let key = Curve25519.Signing.PrivateKey()
        hostKey =
            str("ssh-ed25519") + SSHAgentWire.string(Array(key.publicKey.rawRepresentation))
        sessionID = Array(SHA256.hash(data: Data("\(name) \(id) \(UUID())".utf8)))
        let signature = try? key.signature(for: Data(sessionID))
        stream = GatewaySSHSession(
            id: id, name: name, hostKey: hostKey,
            signature: str("ssh-ed25519") + SSHAgentWire.string(Array(signature ?? Data())))
    }
}

/// The open streams as the record sink lists them.
private final class Hosts: Sendable {
    private struct State {
        var servers: [String: Server] = [:]
        var open: [String]
        var emptyReads: Int
        /// Streams listed beside those of `open`.
        var extra: [GatewaySSHSession] = []
    }
    private let state: Mutex<State>

    init(_ hosts: [String] = ["github.com"], emptyReads: Int = 0) {
        state = Mutex(State(open: hosts, emptyReads: emptyReads))
    }
    func set(_ hosts: [String]) { state.withLock { $0.open = hosts } }
    func add(_ stream: GatewaySSHSession) { state.withLock { $0.extra.append(stream) } }

    /// The server of `name`, open or not.
    func server(_ name: String) -> Server {
        state.withLock { s in
            if let server = s.servers[name] { return server }
            let server = Server(name, id: UInt64(s.servers.count + 1))
            s.servers[name] = server
            return server
        }
    }

    func read() -> [GatewaySSHSession] {
        let names: [String]? = state.withLock {
            if $0.emptyReads > 0 {
                $0.emptyReads -= 1
                return nil
            }
            return $0.open
        }
        guard let names else { return [] }
        return names.map { server($0).stream } + state.withLock { $0.extra }
    }
}

private final class Time: Sendable {
    private let state = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { state.withLock { $0 } }
    func pass(_ duration: Duration) { state.withLock { $0 = $0.advanced(by: duration) } }
}

private final class Signed: Sendable {
    private let state = Mutex<[SSHSigned]>([])
    var all: [SSHSigned] { state.withLock { $0 } }
    func add(_ signed: SSHSigned) { state.withLock { $0.append(signed) } }
}

private final class Lines: Sendable {
    private let state = Mutex<[String]>([])
    var all: [String] { state.withLock { $0 } }
    func add(_ line: String) { state.withLock { $0.append(line) } }
}

private let first = blob("ssh-ed25519", 1)
private let second = blob("ssh-ed25519", 2)
/// Two keys with one comment, which holds an address.
private let both = [first, second].map {
    SSHAgentWire.Identity(blob: $0, comment: Array("me@example.com".utf8))
}

@Suite struct RunSSHAgentTests {
    private struct Rig {
        let relay: RunSSHAgent
        let agent: FakeAgent
        let person: Person
        let hosts: Hosts
        let lines = Lines()
        let time = Time()
        let events = Signed()

        init(
            _ answers: [SSHSignVerdict] = [], mode: FakeAgent.Mode = .good,
            hosts: Hosts = Hosts(), maySign: Bool = true, timesOut: Bool = false,
            whileSigning: @escaping @Sendable () -> Void = {}
        ) {
            let agent = FakeAgent(both, mode: mode, whileSigning: whileSigning)
            let person = Person(answers)
            let lines = lines
            let time = time
            let events = events
            relay = RunSSHAgent(
                parts: SSHRelayParts(
                    agent: agent, openSessions: { hosts.read() }, ask: { await person.ask($0) },
                    maySign: { maySign }, log: { lines.add($0) },
                    sleep: { duration in
                        if duration == RunSSHAgent.requestLimit, !timesOut {
                            try await Task.sleep(for: .seconds(100_000))
                        }
                        try Task.checkCancellation()
                    }, signed: { events.add($0) }, now: { time.now }))
            self.agent = agent
            self.person = person
            self.hosts = hosts
        }

        func list() async -> [UInt8]? { await relay.handle(listMessage) }
        /// A sign-in on the connection to `host`, open or not.
        func sign(
            _ key: [UInt8] = first, user: String = "git", to host: String = "github.com",
            bound: [UInt8]? = nil
        ) async -> [UInt8]? {
            let session = hosts.server(host).sessionID
            let data =
                bound.map {
                    signIn(
                        key, user: user, method: "publickey-hostbound-v00@openssh.com",
                        tail: SSHAgentWire.string($0), sessionID: session)
                } ?? signIn(key, user: user, sessionID: session)
            return await relay.handle(signMessage(key, data: data))
        }
    }

    @Test func theCommentNeverReachesTheGuest() async throws {
        let rig = Rig()
        let reply = try #require(await rig.list())
        let shown = try #require(SSHAgentWire.parseIdentities(reply))
        #expect(shown.map(\.blob) == [first, second])
        #expect(shown.map { String(decoding: $0.comment, as: UTF8.self) } == ["key-1", "key-2"])
    }

    @Test(arguments: [FakeAgent.Mode.missing, .otherType])
    fileprivate func noAgentIsAnEmptyListAndOneLine(mode: FakeAgent.Mode) async {
        let rig = Rig(mode: mode)
        for _ in 0..<2 {
            #expect(await rig.list() == SSHAgentWire.identitiesMessage([]))
        }
        #expect(rig.lines.all == [RunSSHAgent.noAgentMessage])
    }

    @Test func aKeyThatWasNotListedIsNeverSignedWith() async {
        let rig = Rig([.once])
        #expect(await rig.sign() == nil)
        _ = await rig.list()
        #expect(await rig.sign(blob("ssh-ed25519", 7)) == nil)
        #expect(await rig.relay.handle(signMessage(first, data: Array("SSHSIG".utf8))) == nil)
        #expect(await rig.relay.handle([17]) == nil)
        #expect(rig.person.asked.isEmpty && rig.agent.signatures == 0)
    }

    @Test func noOpenStreamMeansNoQuestion() async {
        let rig = Rig([.once], hosts: Hosts([]))
        _ = await rig.list()
        #expect(await rig.sign() == nil)
        #expect(rig.person.asked.isEmpty && rig.agent.signatures == 0)
    }

    @Test func aStreamThatOpensSoonIsWaitedFor() async {
        let rig = Rig([.once], hosts: Hosts(emptyReads: RunSSHAgent.streamPolls))
        _ = await rig.list()
        #expect(await rig.sign() == signed)
    }

    @Test func theQuestionNamesTheOneHostFingerprintAndAnUnusualUser() async {
        let rig = Rig([.once, .once], hosts: Hosts(["b.example", "a.example"]))
        _ = await rig.list()
        _ = await rig.sign(to: "b.example")
        _ = await rig.sign(user: "root", to: "a.example")
        let print = SSHAgentWire.fingerprint(first)
        #expect(rig.person.asked[0].target == "me@example.com")
        #expect(rig.person.asked[0].reason == "b.example (\(print))")
        #expect(rig.person.asked[1].reason == "a.example (\(print)), user root")
        #expect(rig.person.asked.map(\.host) == ["b.example", "a.example"])
        #expect(!rig.lines.all.joined().contains("me@example.com"))
    }

    /// A port 22 stream is open, and the session id is of a server reached another
    /// way.
    @Test func aSessionIdOfAServerWithoutAStreamIsNeverSigned() async {
        let rig = Rig([.once])
        _ = await rig.list()
        #expect(await rig.sign(to: "prod.example") == nil)
        #expect(await rig.sign(to: "prod.example") == nil)
        #expect(rig.person.asked.isEmpty && rig.agent.signatures == 0)
        #expect(rig.lines.all == [RunSSHAgent.noMatchMessage])
    }

    /// Under a session answer for one server, the record of a second one is late.
    @Test func aSessionAnswerNeverSignsForAServerWhoseRecordIsLate() async {
        let rig = Rig([.session, .unanswered])
        _ = await rig.list()
        #expect(await rig.sign() == signed)
        #expect(await rig.sign(to: "second.example") == nil)
        #expect(rig.person.asked.count == 1 && rig.agent.signatures == 1)
        rig.hosts.set(["github.com", "second.example"])
        #expect(await rig.sign(to: "second.example") == nil)
        #expect(rig.person.asked.map(\.host) == ["github.com", "second.example"])
        #expect(rig.agent.signatures == 1)
    }

    @Test func theHostKeyOfAHostboundRequestMustBeTheStreams() async {
        let rig = Rig([.once, .once], hosts: Hosts(["github.com", "other.example"]))
        _ = await rig.list()
        let other = rig.hosts.server("other.example").hostKey
        #expect(await rig.sign(bound: other) == nil)
        #expect(rig.person.asked.isEmpty)
        #expect(await rig.sign(bound: rig.hosts.server("github.com").hostKey) == signed)
    }

    @Test func aSessionIdThatTwoStreamsVouchForIsNotSigned() async {
        let rig = Rig([.once])
        _ = await rig.list()
        var copy = rig.hosts.server("github.com").stream
        copy.id = 99
        copy.name = "evil.example"
        rig.hosts.add(copy)
        #expect(await rig.sign() == nil)
        #expect(rig.person.asked.isEmpty && rig.agent.signatures == 0)
    }

    @Test func aStreamThatEndedSignsNothing() async {
        let rig = Rig([.session])
        _ = await rig.list()
        #expect(await rig.sign() == signed)
        rig.hosts.set([])
        #expect(await rig.sign() == nil)
        #expect(rig.agent.signatures == 1)
    }

    @Test func aThousandRequestsAfterADenyWriteFewLines() async {
        let rig = Rig([.denied])
        _ = await rig.list()
        for _ in 0..<1000 { _ = await rig.sign() }
        #expect(rig.lines.all.count == 1)
        rig.time.pass(.seconds(61))
        _ = await rig.sign()
        #expect(rig.lines.all.count == 2)
        #expect(rig.lines.all.last?.hasSuffix("denied (999 more left out)") == true)
        #expect(rig.events.all.isEmpty)
    }

    @Test func eachSignatureIsAnEventAndARepeatIsCounted() async {
        let rig = Rig([.session])
        _ = await rig.list()
        for _ in 0..<50 { #expect(await rig.sign() == signed) }
        let print = SSHAgentWire.fingerprint(first)
        #expect(
            rig.events.all == [
                SSHSigned(host: "github.com", fingerprint: print, session: true, count: 1)
            ])
        #expect(rig.lines.all.count == 1)
        rig.time.pass(.seconds(61))
        #expect(await rig.sign() == signed)
        #expect(rig.events.all.map(\.count) == [1, 50])
        // What is still counted is written when the run ends.
        #expect(await rig.sign() == signed)
        await rig.relay.end()
        #expect(rig.events.all.map(\.count) == [1, 50, 1])
    }

    @Test func onceCoversOneSignature() async {
        let rig = Rig([.once, .unanswered, .once])
        _ = await rig.list()
        #expect(await rig.sign() == signed)
        #expect(await rig.sign() == nil)
        // An expired question may be asked again.
        #expect(await rig.sign() == signed)
        #expect(rig.person.asked.count == 3 && rig.agent.signatures == 2)
    }

    @Test func aDenyHoldsForTheKeyAndHostWithoutAskingAgain() async {
        let rig = Rig([.denied, .once], hosts: Hosts(["github.com", "other.example"]))
        _ = await rig.list()
        #expect(await rig.sign() == nil)
        #expect(await rig.sign() == nil)
        #expect(await rig.sign(user: "root") == nil)
        #expect(rig.person.asked.count == 1 && rig.agent.signatures == 0)
        #expect(await rig.sign(to: "other.example") == signed)
    }

    @Test func aSessionAnswerCoversOnlyKeyUserAndHost() async {
        let rig = Rig(
            [.session, .unanswered, .unanswered, .unanswered],
            hosts: Hosts(["a.example", "evil.example"]))
        _ = await rig.list()
        #expect(await rig.sign(to: "a.example") == signed)
        #expect(await rig.sign(to: "a.example") == signed)
        #expect(rig.person.asked.count == 1)
        #expect(await rig.sign(to: "evil.example") == nil)
        // The same comment, another key.
        #expect(await rig.sign(second, to: "a.example") == nil)
        #expect(await rig.sign(user: "root", to: "a.example") == nil)
        #expect(rig.person.asked.count == 4 && rig.agent.signatures == 2)
    }

    @Test func aRunThatMayNoLongerSignGetsNothing() async {
        let rig = Rig([.session], maySign: false)
        _ = await rig.list()
        #expect(await rig.sign() == nil)
        #expect(rig.agent.signatures == 0)
    }

    @Test func aStreamThatEndedWhileTheQuestionWaitedStopsTheSignature() async {
        let rig = Rig()
        _ = await rig.list()
        async let reply = rig.sign()
        await until { rig.person.asked.count == 1 }
        rig.hosts.set(["evil.example"])
        rig.person.give(.once)
        #expect(await reply == nil)
        #expect(rig.agent.signatures == 0)
    }

    @Test(arguments: [["evil.example"], []])
    func aSignatureIsDroppedWhenTheStreamEndedWhileTheAgentSigned(after: [String]) async {
        let hosts = Hosts()
        let rig = Rig([.session], hosts: hosts, whileSigning: { hosts.set(after) })
        _ = await rig.list()
        #expect(await rig.sign() == nil)
        #expect(rig.agent.signatures == 1 && rig.events.all.isEmpty)
    }

    @Test func oneQuestionAtATimeAndOnceSignsOne() async {
        let rig = Rig()
        _ = await rig.list()
        async let one = rig.sign()
        await until { rig.person.asked.count == 1 }
        async let two = rig.sign()
        await until { await rig.relay.waitingCount == 1 }
        #expect(rig.person.asked.count == 1)
        rig.person.give(.once)
        await until { rig.person.asked.count == 2 }
        rig.person.give(.denied)
        let replies = [await one, await two]
        #expect(replies.filter { $0 == signed }.count == 1)
        #expect(rig.agent.signatures == 1)
    }

    @Test func theRunsEndWhileAskingSignsNothing() async {
        let rig = Rig()
        _ = await rig.list()
        async let one = rig.sign()
        await until { rig.person.asked.count == 1 }
        async let two = rig.sign()
        await until { await rig.relay.waitingCount == 1 }
        await rig.relay.end()
        #expect(await one == nil)
        #expect(await two == nil)
        #expect(await rig.sign() == nil)
        #expect(await rig.list() == nil)
        #expect(rig.agent.signatures == 0)
    }

    @Test func aQuestionPastTheGuestsLimitFails() async {
        let rig = Rig(timesOut: true)
        #expect(await rig.sign() == nil)
        #expect(rig.agent.signatures == 0)
    }

    @Test func anAgentThatHangsIsEndedByTheRunsEnd() async {
        let rig = Rig(mode: .hangs)
        async let reply = rig.list()
        await rig.relay.end()
        #expect(await reply == nil)
    }
}

/// The clear-text exchanges of real `sshd` and `ssh` runs with keys made for them and thrown
/// away: the same file as the gateway's tests read.
private struct Transcript: Decodable, Sendable {
    var name: String
    var hostKey: Data
    var signature: Data
    var sessionId: Data

    static func all() throws -> [Transcript] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("gateway/internal/proxy/testdata/ssh_kex.json")
        return try JSONDecoder().decode([Transcript].self, from: Data(contentsOf: file))
    }

    func verifies(
        _ session: Data? = nil, hostKey key: Data? = nil, signature other: Data? = nil
    ) -> Bool {
        SSHSessionProof.verifies(
            sessionID: Array(session ?? sessionId), hostKey: Array(key ?? hostKey),
            signature: Array(other ?? signature))
    }
}

@Suite struct SSHSessionProofTests {
    @Test func realExchangesProveTheirSessionAndNothingElse() throws {
        let all = try Transcript.all()
        #expect(all.count == 11)
        for one in all {
            // RSA with SHA-1 proves nothing.
            guard one.name != "sha1rsa-curve25519" else {
                #expect(!one.verifies())
                continue
            }
            #expect(one.verifies(), "\(one.name)")
            for other in all where other.name != one.name {
                #expect(!one.verifies(other.sessionId), "\(one.name) of \(other.name)")
                #expect(!one.verifies(signature: other.signature))
            }
            var flipped = one.signature
            flipped[flipped.endIndex - 1] ^= 1
            #expect(!one.verifies(signature: flipped), "\(one.name)")
            var session = one.sessionId
            session[session.startIndex] ^= 1
            #expect(!one.verifies(session), "\(one.name)")
        }
    }

    @Test func cutAndFlippedBlobsNeverTrap() throws {
        for one in try Transcript.all() {
            for length in 0..<one.hostKey.count {
                #expect(!one.verifies(hostKey: Data(one.hostKey.prefix(length))))
            }
            for length in 0..<one.signature.count {
                #expect(!one.verifies(signature: Data(one.signature.prefix(length))))
            }
            #expect(!one.verifies(hostKey: one.hostKey + [0]))
            #expect(!one.verifies(signature: one.signature + [0]))
            for index in 0..<min(one.hostKey.count, 64) {
                var key = one.hostKey
                key[key.startIndex + index] ^= 0xFF
                #expect(!one.verifies(hostKey: key), "\(one.name) at \(index)")
            }
        }
    }
}

/// A socket of the test's own; no test talks to the agent of this Mac.
private func listening(_ path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    _ = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    listen(fd, 4)
    return fd
}

@Suite struct MacSSHAgentTests {
    private func folder() throws -> String {
        let folder = "/tmp/av-ssh-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: false)
        return folder
    }

    /// launchd listens on the Mac's own agent socket, so its peer is root.
    @Test func thePeerIsThisUserOrRoot() {
        #expect(MacSSHAgent.trustsPeer(502, user: 502))
        #expect(MacSSHAgent.trustsPeer(0, user: 502))
        #expect(!MacSSHAgent.trustsPeer(503, user: 502))
    }

    @Test func onlyAnAbsoluteSocketOfTheUserThatIsNoLinkIsUsed() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let fd = listening(folder + "/s")
        defer { close(fd) }
        try FileManager.default.createSymbolicLink(
            atPath: folder + "/link", withDestinationPath: folder + "/s")
        FileManager.default.createFile(atPath: folder + "/file", contents: Data())
        #expect(MacSSHAgent.check(folder + "/s"))
        #expect(!MacSSHAgent.check(folder + "/s", user: getuid() + 1))
        #expect(!MacSSHAgent.check(folder + "/link"))
        #expect(!MacSSHAgent.check(folder + "/file"))
        #expect(!MacSSHAgent.check(folder + "/missing"))
        #expect(!MacSSHAgent.check("s"))
        #expect(!MacSSHAgent(path: nil).isUsable)
    }

    @Test(arguments: [true, false])
    func oneMessageAndOneBoundedReply(tooLong: Bool) async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let fd = listening(folder + "/s")
        defer { close(fd) }
        let server = Thread {
            let peer = accept(fd, nil, nil)
            var buffer = [UInt8](repeating: 0, count: 16)
            _ = recv(peer, &buffer, 5, MSG_WAITALL)
            let reply: [UInt8] =
                tooLong ? SSHAgentWire.uint32(256 * 1024 + 1) : SSHAgentWire.string([12, 0])
            _ = reply.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }
            close(peer)
        }
        server.start()
        let agent = MacSSHAgent(path: folder + "/s")
        if tooLong {
            await #expect(throws: AviaryError.self) {
                try await agent.exchange(listMessage, limit: .seconds(600))
            }
        } else {
            #expect(try await agent.exchange(listMessage, limit: .seconds(600)) == [12, 0])
        }
    }
}

/// When `configureRun` carries `sshAgent`.
@Suite struct SSHAgentFlagTests {
    @Test func everyConditionMustHold() {
        func sends(
            _ protocolNumber: Int? = 17, kind: Bool = true, mode: NetworkMode = .allowlist,
            usable: Bool = true
        ) -> Bool {
            RunCoordinator.sendsSSHAgent(
                guestProtocol: protocolNumber, kindAllowed: kind, mode: mode, agentUsable: usable)
        }
        #expect(sends())
        #expect(sends(mode: .open))
        #expect(!sends(16))
        #expect(!sends(nil))
        #expect(!sends(kind: false))
        #expect(!sends(mode: .blocked))
        #expect(!sends(mode: .agentMcp))
        #expect(!sends(usable: false))
    }
}

/// The frame of the guest's agent socket through the coordinator.
@Suite struct RunSSHAgentFrameTests {
    private func replies(_ w: World) -> [GuestSSHAgentReply] {
        (w.vms.firstChannels?.sent ?? []).compactMap {
            if case .sshAgentReply(let reply) = $0 { return reply }
            return nil
        }
    }

    @Test(arguments: [16, 17])
    func onlyARunWithTheSocketReachesTheAgent(protocolNumber: Int) async throws {
        let agent = FakeAgent(both)
        let w = World(
            context: AgentDefinition.Context(managedSettings: "/etc/claude-code/managed.json"),
            mcpFolder: "/nonexistent-aviary-test", sshAgent: agent)
        w.config.set(FrozenRunConfig(configHash: "h"))
        // A base image of Aviary's own, the one kind that is sent the guide.
        w.images.decide(
            .boot(
                RunImage(
                    id: .base(BaseImageID(generator: ULIDGenerator())), version: 1,
                    digest: "sha256:01", disk: FakeImages.image.disk), warning: nil))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        let started = try await w.startRunning()
        let flags = (w.vms.firstChannels?.sent ?? []).compactMap {
            if case .configureRun(let run) = $0 { return run.sshAgent }
            return nil
        }
        #expect(flags == [protocolNumber == 17])
        // The guide names the socket only when the run gets it.
        let guides = (w.vms.firstChannels?.sent ?? []).compactMap {
            if case .configureRun(let run) = $0 {
                return run.systemFiles.first { $0.path == "/etc/claude-code/CLAUDE.md" }
                    .map { String(decoding: $0.data, as: UTF8.self) }
            }
            return nil
        }
        #expect(guides.count == 1)
        #expect(guides.first?.contains("Git over SSH works") == (protocolNumber == 17))
        #expect(guides.first?.contains("No SSH key is available") == (protocolNumber != 17))
        w.vms.firstChannels?.post(
            .sshAgentRequest(GuestSSHAgentRequest(id: 1, message: listMessage)))
        await until { !replies(w).isEmpty }
        if protocolNumber == 17 {
            let message = try #require(replies(w).first?.message)
            #expect(SSHAgentWire.parseIdentities(message)?.count == 2)
        } else {
            #expect(replies(w) == [GuestSSHAgentReply(id: 1)])
        }
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }
}
