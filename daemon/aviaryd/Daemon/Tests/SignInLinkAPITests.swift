import AviaryCredentials
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// Premium plan ruling G5: `signInWays` with `link` chooses the way that links to Claude Code's
// Keychain item. The item is a fake; no test reaches the Keychain.

/// A fake item of this Mac.
private final class FakeLinkedItem: HostKeychainReading, Sendable {
    let text = Mutex<String?>(nil)
    let reads = Mutex(0)

    let modes = Mutex<[HostKeychainReadMode]>([])

    func readItem(service: String, mode: HostKeychainReadMode) throws(HostKeychainReadFailure)
        -> WipedBytes
    {
        reads.withLock { $0 += 1 }
        modes.withLock { $0.append(mode) }
        guard let text = text.withLock({ $0 }) else { throw .notFound }
        return WipedBytes(copying: Array(text.utf8))
    }
}

/// Records each `set`, and lists what was set.
private final class RecordingCredentials: CredentialManaging {
    struct Saved: Sendable {
        var slot: String
        var kind: CredentialKind
        var hosts: [String]
        var isMarker: Bool
    }
    let saved = Mutex<[Saved]>([])

    func set(_ credential: CheckedCredential, secret: Secret) async throws(AviaryError)
        -> CredentialSummary
    {
        saved.withLock {
            $0.append(
                Saved(
                    slot: credential.slot.rawValue, kind: credential.kind,
                    hosts: credential.hosts, isMarker: HostKeychainLink.isMarker(secret)))
        }
        return try await list()[0]
    }

    func remove(_ slot: SlotName) async throws(AviaryError) {}

    func list() async throws(AviaryError) -> [CredentialSummary] {
        saved.withLock { $0 }.map {
            CredentialSummary(
                slot: $0.slot, label: "Claude Code on this Mac", kind: .header,
                header: "authorization", formatPrefix: "Bearer ", hosts: $0.hosts,
                placeholderPrefix: Placeholder.defaultPrefix, hasSecret: true, createdAt: 1)
        }
    }
}

@Suite("signInWays API: the link to this Mac's sign-in") struct SignInLinkAPITests {
    static let token = "sk-ant-oat01-LINKED-0123456789"
    static let refresh = "REFRESH-MARKER-0c4e2b"

    static func item(expiresAt: Int64 = 4_000_000_000_000) -> String {
        #"{"claudeAiOauth":{"accessToken":"\#(token)","refreshToken":"\#(refresh)","expiresAt":\#(expiresAt)}}"#
    }

    static let credential = RunAgentCredential(
        slot: "anthropic", hosts: ["api.anthropic.com"],
        choices: SignInWaysAPITests.credential.choices + [
            .init(
                id: "claude-code-mac", title: "Claude Code on this Mac",
                environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization",
                format: "Bearer {secret}",
                setup: .hostKeychain(
                    AgentDefinition.allowedHostKeychainItems[0], tokenPrefix: "sk-ant-oat01-"))
        ])

    private func services(
        _ fixture: ServeFixture, item: FakeLinkedItem, store: RecordingCredentials
    ) -> ServeServices {
        var services = fixture.services
        services.credentials = store
        services.agentCredentials = { $0 == "claude-code" ? [Self.credential] : nil }
        services.hostKeychain = HostKeychainLinks(
            reader: item, now: { Date(timeIntervalSince1970: 1_900_000_000) })
        return services
    }

    private func ask(_ services: ServeServices, link: String?) async -> (Data?, Data?) {
        let api = DaemonAPI(services: services, state: ServeState())
        let request = try! XPCEnvelope.encode(
            SignInWaysRequest(agentId: "claude-code", link: link))
        return await withCheckedContinuation { continuation in
            api.signInWays(request: request) { payload, error in
                continuation.resume(returning: (payload, error))
            }
        }
    }

    private func expectNoSecret(_ reply: (Data?, Data?)) {
        for part in [reply.0, reply.1].compactMap({ $0 }) {
            #expect(part.range(of: Data(Self.token.utf8)) == nil)
            #expect(part.range(of: Data(Self.refresh.utf8)) == nil)
            #expect(part.range(of: Data(HostKeychainLink.markerText.utf8)) == nil)
        }
    }

    /// Choosing the link reads the item once and stores only the marker, under the way's
    /// header, format and the definition's hosts.
    @Test func choosingTheLinkStoresOnlyTheMarker() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let item = FakeLinkedItem()
        item.text.withLock { $0 = Self.item() }
        let store = RecordingCredentials()
        let reply = await ask(services(fixture, item: item, store: store), link: "claude-code-mac")
        let decoded = try XPCEnvelope.decodeReply(
            SignInWaysReply.self, payload: reply.0, error: reply.1)
        #expect(item.reads.withLock { $0 } == 1)
        // Choosing the way is the only read that may show macOS's prompt.
        #expect(item.modes.withLock { $0 } == [.mayPrompt])
        let saved = store.saved.withLock { $0 }
        #expect(saved.count == 1)
        #expect(saved.first?.slot == "anthropic-claude-code-mac")
        #expect(saved.first?.kind == .header(name: "authorization", format: "Bearer {secret}"))
        #expect(saved.first?.hosts == ["api.anthropic.com"])
        #expect(saved.first?.isMarker == true)
        let way = try #require(decoded.ways.first { $0.id == "claude-code-mac" })
        #expect(way.state == .stored)
        #expect(way.note == nil)
        #expect(
            way.setup
                == .hostKeychain(service: "Claude Code-credentials", tokenPrefix: "sk-ant-oat01-"))
        expectNoSecret(reply)
    }

    /// Security: a failed read stores nothing, answers the plain sentence, and the way's row
    /// says the same on the next list.
    @Test func aFailedReadStoresNothingAndLeavesANote() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let item = FakeLinkedItem()
        item.text.withLock { $0 = Self.item(expiresAt: 1_000_000_000_000) }
        let store = RecordingCredentials()
        let services = services(fixture, item: item, store: store)
        let reply = await ask(services, link: "claude-code-mac")
        #expect(reply.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
        #expect(error.message == "Open Claude Code on this Mac once, then try again.")
        #expect(store.saved.withLock { $0 }.isEmpty)
        expectNoSecret(reply)

        let listed = await ask(services, link: nil)
        let decoded = try XPCEnvelope.decodeReply(
            SignInWaysReply.self, payload: listed.0, error: listed.1)
        let way = try #require(decoded.ways.first { $0.id == "claude-code-mac" })
        #expect(way.state == .empty)
        #expect(way.note == "Open Claude Code on this Mac once, then try again.")
        #expect(decoded.ways.first { $0.id == "subscription" }?.note == nil)
        #expect(item.reads.withLock { $0 } == 1)
    }

    /// Security: the marker cannot be pasted as a secret, for any slot, so only choosing the
    /// link stores it. A value that only starts like it is stored.
    @Test func setCredentialRefusesTheMarker() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let store = RecordingCredentials()
        let api = DaemonAPI(
            services: services(fixture, item: FakeLinkedItem(), store: store), state: ServeState())
        func set(_ slot: String, _ value: String) async -> (Data?, Data?) {
            let request = try! XPCEnvelope.encode(
                SetCredentialRequest(
                    slot: slot, label: "Anthropic", kind: .header, header: "authorization",
                    format: "Bearer {secret}", hosts: ["api.anthropic.com"], placeholderPrefix: nil)
            )
            return await withCheckedContinuation { continuation in
                api.setCredential(request: request, secret: Data(value.utf8)) { payload, error in
                    continuation.resume(returning: (payload, error))
                }
            }
        }
        for slot in ["anthropic-claude-code-mac", "anthropic-subscription", "github"] {
            let reply = await set(slot, HostKeychainLink.markerText)
            #expect(reply.0 == nil)
            let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
            #expect(error.code == .configInvalid)
            expectNoSecret(reply)
        }
        #expect(store.saved.withLock { $0 }.isEmpty)
        let near = await set("anthropic-subscription", HostKeychainLink.markerText + "x")
        #expect(near.1 == nil)
        #expect(store.saved.withLock { $0 }.count == 1)
    }

    /// Security: `link` names only a link way; another way or an unknown id reads and stores
    /// nothing, and the id is not echoed.
    @Test func linkRefusesAWayThatIsNotALink() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let item = FakeLinkedItem()
        item.text.withLock { $0 = Self.item() }
        let store = RecordingCredentials()
        for id in ["subscription", "api-key", "no-such-way-XYZ"] {
            let reply = await ask(services(fixture, item: item, store: store), link: id)
            #expect(reply.0 == nil)
            let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
            #expect(!error.message.contains("XYZ"))
        }
        #expect(item.reads.withLock { $0 } == 0)
        #expect(store.saved.withLock { $0 }.isEmpty)
    }

    // MARK: A sign-in file way (next version plan, F4; review N2)

    static let fileToken: String = {
        func part(_ text: String) -> String {
            Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return part(#"{"alg":"RS256"}"#) + "." + part(#"{"exp":4000000000}"#) + ".FILE-SIG-77"
    }()

    static let fileCredential = RunAgentCredential(
        slot: "openai-chatgpt", hosts: ["chatgpt.com"],
        choices: [
            .init(
                id: "chatgpt-mac", title: "Codex on this Mac (ChatGPT subscription)",
                environment: "AVIARY_CODEX_CHATGPT_PLACEHOLDER", header: "authorization",
                format: "Bearer {secret}",
                setup: .hostFile(AgentDefinition.allowedHostFiles[0], tokenPrefix: "eyJ"))
        ])

    /// A temporary home folder; `auth` nil leaves `.codex/auth.json` out.
    private static func home(auth: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-signin-file-\(UUID().uuidString)")
        let codex = url.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        if let auth {
            let file = codex.appendingPathComponent("auth.json")
            try Data(auth.utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return url
    }

    private func fileServices(
        _ fixture: ServeFixture, home: URL, store: RecordingCredentials
    ) -> ServeServices {
        var services = services(fixture, item: FakeLinkedItem(), store: store)
        services.agentCredentials = {
            $0 == "claude-code" ? [Self.credential, Self.fileCredential] : nil
        }
        services.hostFiles = RunHostFile.Reader(
            home: home.path, owner: getuid(), now: { Date(timeIntervalSince1970: 1_900_000_000) })
        return services
    }

    /// N2: a file way is listed as a file way, not as a Keychain item. Choosing it reads the
    /// file once and stores only the marker, under the way's own host.
    @Test func choosingTheFileWayStoresOnlyTheMarker() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let home = try Self.home(
            auth:
                #"{"tokens":{"access_token":"\#(Self.fileToken)","refresh_token":"\#(Self.refresh)","account_id":"acc-1"}}"#
        )
        defer { try? FileManager.default.removeItem(at: home) }
        let store = RecordingCredentials()
        let reply = await ask(fileServices(fixture, home: home, store: store), link: "chatgpt-mac")
        let decoded = try XPCEnvelope.decodeReply(
            SignInWaysReply.self, payload: reply.0, error: reply.1)
        let saved = store.saved.withLock { $0 }
        #expect(saved.count == 1)
        #expect(saved.first?.slot == "openai-chatgpt-chatgpt-mac")
        #expect(saved.first?.hosts == ["chatgpt.com"])
        #expect(saved.first?.isMarker == true)
        let way = try #require(decoded.ways.first { $0.id == "chatgpt-mac" })
        #expect(way.setup == .hostFile(path: "~/.codex/auth.json", tokenPrefix: "eyJ"))
        #expect(way.setup.isLink)
        #expect(way.state == .stored)
        for part in [reply.0, reply.1].compactMap({ $0 }) {
            #expect(part.range(of: Data(Self.fileToken.utf8)) == nil)
            #expect(part.range(of: Data(Self.refresh.utf8)) == nil)
        }
    }

    /// Security: a missing file is refused and nothing is stored.
    @Test func aMissingFileStoresNothing() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let home = try Self.home(auth: nil)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = RecordingCredentials()
        let reply = await ask(fileServices(fixture, home: home, store: store), link: "chatgpt-mac")
        #expect(reply.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
        #expect(error.message.contains("codex login"))
        #expect(store.saved.withLock { $0 }.isEmpty)
    }
}
