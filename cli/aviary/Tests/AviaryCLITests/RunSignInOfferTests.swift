import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

// First-test fixes F10 (C62): `aviary run` offers a sign-in at a terminal when the start found
// none, then tries the start once more.

/// What the fake offer saw and did.
final class Offers: Sendable {
    let agents = Mutex<[String]>([])
}

extension RunWorld {
    func runOffering(
        _ arguments: [String], atTerminal: Bool = true, interactive: Bool = true,
        offers: Offers, answer: @escaping @Sendable (RunWorld) -> Bool
    ) async throws -> Int32 {
        var arguments = arguments
        if interactive, !arguments.contains("-i") { arguments.insert("-i", at: 1) }
        let command = try #require(try AviaryCommand.parseAsRoot(arguments) as? RunCommand)
        var services = services(atTerminal: atTerminal)
        services.offerSignIn = { [self] agent, _, _ in
            offers.agents.withLock { $0.append(agent) }
            return answer(self)
        }
        return await command.perform(in: context, services: services)
    }

    var startCount: Int { daemon.state.withLock { $0.requests.count } }
}

@Suite(.serialized) struct RunSignInOfferTests {
    static let missing = AviaryError(.credentialMissing, message: "claude-code has no sign-in.")

    private func world() throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.startError = Self.missing }
        return world
    }

    @Test func withoutATerminalTheOldFailureStays() async throws {
        let world = try world()
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], atTerminal: false, offers: offers, answer: { _ in true })
        #expect(status == RunExit.status(for: Self.missing))
        #expect(offers.agents.withLock { $0.isEmpty })
        #expect(world.startCount == 1)
        #expect(world.stderr.contains("has no sign-in"))
    }

    @Test func noKeepsTheOldFailure() async throws {
        let world = try world()
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], offers: offers, answer: { _ in false })
        #expect(status == RunExit.status(for: Self.missing))
        #expect(offers.agents.withLock { $0 } == ["claude-code"])
        #expect(world.startCount == 1)
    }

    @Test func aFailedSignInKeepsTheOldFailure() async throws {
        // The offer said yes but stored nothing: it reports false, as `offer` does.
        let world = try world()
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], offers: offers, answer: { _ in false })
        #expect(status == RunExit.status(for: Self.missing))
        #expect(world.startCount == 1)
    }

    @Test func aSuccessfulSignInRetriesOnce() async throws {
        let world = try world()
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], interactive: false, offers: offers,
            answer: { world in
                world.daemon.state.withLock { $0.startError = nil }
                return true
            })
        #expect(status == 0)
        #expect(world.startCount == 2)
        #expect(offers.agents.withLock { $0.count } == 1)
    }

    @Test func aSecondMissingSignInIsNotOfferedAgain() async throws {
        let world = try world()
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], offers: offers, answer: { _ in true })
        #expect(status == RunExit.status(for: Self.missing))
        #expect(world.startCount == 2)
        #expect(offers.agents.withLock { $0.count } == 1)
    }

    @Test func anotherErrorIsNotOffered() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.startError = AviaryError(.internal, message: "no") }
        let offers = Offers()
        let status = try await world.runOffering(
            ["run", "--"], offers: offers, answer: { _ in true })
        #expect(status == 70)
        #expect(offers.agents.withLock { $0.isEmpty })
        #expect(world.startCount == 1)
    }

    // MARK: The offer itself

    static let apiKey = SignInWay(
        credential: "anthropic", id: "api-key", title: "API key", setup: .paste,
        slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
        hosts: ["api.anthropic.com"], state: .empty)

    private func offer(
        _ world: RunWorld, agent: String = "claude-code", ask: Bool, secret: Data,
        asked: Offers
    ) async -> Bool {
        let services = SignInServices(
            credential: CredentialServices(
                launcher: world.launcher(),
                readSecret: { _ throws(SecretInputError) in secret }),
            atTerminal: { true }, capture: { _, _ in .exited(0) },
            choose: { _ in .picked(0) })
        let connection = world.daemon.connection()
        defer { connection.close() }
        return await SignInCommand.offer(
            agent: agent, connection: connection, context: world.context, services: services,
            ask: { question in
                asked.agents.withLock { $0.append(question) }
                return ask
            })
    }

    @Test func theOfferAsksThenSignsIn() async throws {
        let world = try RunWorld()
        world.setWays([Self.apiKey])
        let asked = Offers()
        let stored = await offer(
            world, ask: true, secret: Data("sk-ant-api-0123456789".utf8), asked: asked)
        #expect(stored)
        #expect(asked.agents.withLock { $0 } == ["claude-code has no sign-in. Sign in now?"])
        #expect(world.daemon.credentials.withLock { $0.sets.count } == 1)
    }

    @Test func noAsksNothingOfTheDaemon() async throws {
        let world = try RunWorld()
        world.setWays([Self.apiKey])
        let asked = Offers()
        #expect(!(await offer(world, ask: false, secret: Data("x".utf8), asked: asked)))
        #expect(world.daemon.eventsFake.withLock { $0.signInWaysAsked.isEmpty })
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test func aFailedSignInIsFalse() async throws {
        let world = try RunWorld()
        world.setWays([Self.apiKey])
        let asked = Offers()
        #expect(!(await offer(world, ask: true, secret: Data(), asked: asked)))
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test func aBadAgentIsNeverAsked() async throws {
        let world = try RunWorld()
        let asked = Offers()
        #expect(
            !(await offer(
                world, agent: "Bad\u{1B}[2J", ask: true, secret: Data("x".utf8), asked: asked)))
        #expect(asked.agents.withLock { $0.isEmpty })
    }
}
