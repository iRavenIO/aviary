import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Answers the three credential calls from memory. No Keychain, no daemon.
final class FakeCredentialsClient: CredentialsClient, @unchecked Sendable {
    private let lock = NSLock()
    var slots: [CredentialSummary] = []
    var failSet: AviaryError?
    var failList = false
    var failRemove = false
    /// Runs inside `setCredential`, to see the model while the call is open.
    var duringSet: (@Sendable () async -> Void)?
    private(set) var listCalls = 0
    private(set) var sets: [(request: SetCredentialRequest, secret: Data)] = []
    private(set) var removed: [String] = []

    func listCredentials() async throws -> [CredentialSummary] {
        try lock.withLock {
            listCalls += 1
            if failList { throw AviaryError(.internal, message: "List failed.") }
            return slots
        }
    }

    func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
        -> CredentialSummary
    {
        await duringSet?()
        let failure: AviaryError? = lock.withLock {
            sets.append((request, secret))
            return failSet
        }
        if let failure { throw failure }
        let summary = CredentialSummary(
            slot: request.slot, label: request.label, kind: request.kind,
            header: request.header ?? "authorization", formatPrefix: "",
            hosts: request.hosts, placeholderPrefix: "avx_ph_", hasSecret: true,
            createdAt: EpochMicroseconds(1))
        lock.withLock { slots = [summary] }
        return summary
    }

    func removeCredential(_ slot: String) async throws -> CredentialRemoved {
        try lock.withLock {
            if failRemove { throw AviaryError(.notFound, message: "No such slot.") }
            removed.append(slot)
            slots.removeAll { $0.slot == slot }
            return CredentialRemoved(slot: slot)
        }
    }
}

@MainActor
@Suite("CredentialsModel")
struct CredentialsModelTests {
    nonisolated private static let token = "sk-ant-oat01-SECRET-VALUE"

    @Test func subscriptionSendsTheBearerRequest() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.subscription)
        model.secret = Self.token
        await model.save()
        let sent = try #require(client.sets.first)
        #expect(sent.request.slot == "anthropic")
        #expect(sent.request.kind == .header)
        #expect(sent.request.header == "authorization")
        #expect(sent.request.format == "Bearer {secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
        #expect(String(decoding: sent.secret, as: UTF8.self) == Self.token)
        #expect(model.choice == nil)
    }

    @Test func apiKeySendsTheKeyHeaderRequest() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.apiKey)
        model.secret = Self.token
        await model.save()
        let sent = try #require(client.sets.first)
        #expect(sent.request.slot == "anthropic")
        #expect(sent.request.header == "x-api-key")
        #expect(sent.request.format == "{secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
    }

    @Test func pastedWhitespaceIsTrimmed() async throws {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.apiKey)
        model.secret = "  \(Self.token)\n"
        await model.save()
        #expect(
            String(decoding: try #require(client.sets.first).secret, as: UTF8.self) == Self.token)
    }

    @Test func fieldIsEmptyWhileTheCallRuns() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        let box = FieldBox()
        client.duringSet = { box.set(await MainActor.run { model.secret }) }
        model.open(.subscription)
        model.secret = Self.token
        await model.save()
        #expect(box.value == "")
        #expect(model.secret.isEmpty)
        #expect(model.errorText == nil)
    }

    @Test func openDuringASaveChangesNothingAndLeavesNoSecret() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        let seen = FieldBox()
        client.duringSet = {
            await MainActor.run {
                model.open(.apiKey)
                model.open(nil)
                seen.set(model.choice?.rawValue ?? "none")
            }
        }
        model.open(.subscription)
        model.secret = Self.token
        await model.save()
        #expect(seen.value == "subscription")
        #expect(client.sets.first?.request.header == "authorization")
        #expect(model.choice == nil)
        #expect(model.secret.isEmpty)
    }

    @Test func discardFormClearsTheSecretAndClosesTheForm() {
        let model = CredentialsModel(client: FakeCredentialsClient())
        model.open(.apiKey)
        model.secret = Self.token
        model.discardForm()
        #expect(model.secret.isEmpty)
        #expect(model.choice == nil)
        #expect(model.errorText == nil)
    }

    @Test func secretIsClearedAfterFailureAndNotInTheError() async {
        let client = FakeCredentialsClient()
        client.failSet = AviaryError(
            .internal, message: "Could not store \(Self.token) in the Keychain.")
        let model = CredentialsModel(client: client)
        model.open(.subscription)
        model.secret = Self.token
        await model.save()
        #expect(model.secret.isEmpty)
        let text = model.errorText ?? ""
        #expect(!text.isEmpty)
        #expect(!text.contains(Self.token))
        #expect(!text.contains("SECRET-VALUE"))
        #expect(model.choice == .subscription)
        #expect(!model.isBusy)
    }

    @Test func foreignErrorGetsAFixedSentence() async {
        struct Odd: Error, CustomStringConvertible {
            var description: String { "leaks \(CredentialsModelTests.token)" }
        }
        let text = CredentialsModel.sentence(Odd(), redacting: Self.token)
        #expect(!text.contains(Self.token))
        #expect(text.hasSuffix("."))
    }

    @Test func emptySecretIsRefusedWithoutACall() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.subscription)
        model.secret = "  \n "
        await model.save()
        #expect(client.sets.isEmpty)
        #expect(model.errorText != nil)
        #expect(model.secret.isEmpty)
    }

    @Test func successRefreshesTheList() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.subscription)
        model.secret = Self.token
        await model.save()
        #expect(client.listCalls == 1)
        #expect(model.credentials.map(\.slot) == ["anthropic"])
        #expect(model.credentials.first?.hasSecret == true)
    }

    @Test func removeAsksOnceThenRemoves() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.open(.apiKey)
        model.secret = Self.token
        await model.save()
        await model.confirmRemove()
        #expect(client.removed.isEmpty)  // nothing asked yet
        model.askRemove("anthropic")
        #expect(model.pendingRemoval == "anthropic")
        await model.confirmRemove()
        #expect(client.removed == ["anthropic"])
        #expect(model.credentials.isEmpty)
        #expect(model.pendingRemoval == nil)
    }

    @Test func cancelledRemovalCallsNothing() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        model.askRemove("anthropic")
        model.cancelRemove()
        await model.confirmRemove()
        #expect(client.removed.isEmpty)
    }

    @Test func listFailureShowsOneSentence() async {
        let client = FakeCredentialsClient()
        client.failList = true
        let model = CredentialsModel(client: client)
        await model.refresh()
        #expect(model.errorText == "List failed.")
    }

    @Test func closingTheFormClearsTheField() {
        let model = CredentialsModel(client: FakeCredentialsClient())
        model.open(.apiKey)
        model.secret = Self.token
        model.open(nil)
        #expect(model.secret.isEmpty)
        #expect(model.choice == nil)
    }

    @Test func wipeEmptiesTheBytes() {
        var data = Data(Self.token.utf8)
        CredentialsModel.wipe(&data)
        #expect(data.isEmpty)
    }
}

private final class FieldBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ new: String) { lock.withLock { stored = new } }
}
