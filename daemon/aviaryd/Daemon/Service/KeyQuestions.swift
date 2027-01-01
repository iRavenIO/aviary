import AviaryCredentials
import AviaryGateway
import AviaryKit
import Foundation

/// Takes a question of av-injector about a key to the person, and the answer back. The request in
/// the VM waits meanwhile. Whatever fails on the way refuses the key.
struct KeyQuestions: Sendable {
    let credentials: CredentialStore
    let gateways: any RunGatewayPushing
    let project: @Sendable (RunID) async -> String?
    let ask: @Sendable (RunID, String, GatewayKeyQuestion) async -> AccessAnswer
    let used: @Sendable (RunID, String, GatewayKeyUse) async -> Void
    let line: @Sendable (String) -> Void

    func answer(_ question: GatewayKeyQuestion, run: RunID) async {
        let answer = await decide(question, run: run)
        do {
            try await gateways.push(keyAnswer: answer, id: question.id, run: run)
        } catch {
            line("run \(run.rawValue) key answer not taken: \(error.message)")
        }
    }

    func record(_ use: GatewayKeyUse, run: RunID) async {
        let slots = (try? await credentials.list()) ?? []
        let label = slots.first { $0.name.rawValue == use.slot }?.label
        await used(run, label ?? use.slot, use)
    }

    private func decide(_ question: GatewayKeyQuestion, run: RunID) async -> GatewayKeyAnswer {
        let slots = (try? await credentials.list()) ?? []
        guard let slot = slots.first(where: { $0.name.rawValue == question.slot }),
            slot.hosts.contains(question.host)
        else { return .refuse }
        switch await ask(run, slot.label, question) {
        case .deny: return .refuse
        case .once: return .once
        case .session: return .run
        case .project:
            do {
                guard let project = await project(run) else { return .run }
                try await credentials.allow(
                    slot: question.slot, project: project, host: question.host)
            } catch {
                line("run \(run.rawValue) key answer not kept for the project")
            }
            return .run
        }
    }
}
