import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation

/// The reply of `signInWays`: the ways of an agent's credentials with their state.
/// Built from the store's listing, which holds no secret, so no secret can reach the reply.
enum SignInWayList {
    /// `note` gives the sentence of the last failed read of a link way's slot.
    static func reply(
        _ credentials: [RunAgentCredential], held: [CredentialSummary],
        policy: PolicyDocument? = nil,
        note: (String) -> String? = { _ in nil }
    ) -> SignInWaysReply {
        // Only a record with a secret is a credential (as `RunGateways` counts it).
        var records: [String: RunSignIn.Stored] = [:]
        for summary in held where summary.hasSecret {
            switch summary.kind {
            case .header:
                records[summary.slot] = RunSignIn.Stored(
                    header: summary.header, format: summary.formatPrefix + "{secret}",
                    hosts: summary.hosts)
            case .basic:
                records[summary.slot] = RunSignIn.Stored(
                    header: nil, format: nil, hosts: summary.hosts)
            }
        }
        // Only the ways `allow` on `run.agent.signIn` lets a run use are offered.
        // The choices are narrowed first, as at a start, so `current` is the way a run takes.
        let narrowed = credentials.map { credential in
            var credential = credential
            let allowed = Set(
                PolicyDocument.offeredWays(credential.choices.map(\.id), under: policy))
            credential.choices.removeAll { !allowed.contains($0.id) }
            return credential
        }
        let found = RunSignIn.ways(narrowed, stored: { records[$0] })
        return SignInWaysReply(
            ways: found.ways.map { way($0, note: note) }, current: found.current)
    }

    private static func way(_ listed: RunSignIn.Listed, note: (String) -> String?) -> SignInWay {
        let choice = listed.choice
        let setup: SignInWaySetup
        switch choice.setup {
        case .paste:
            setup = .paste
        case .hostCommand(let argv, let tokenPrefix):
            setup = .hostCommand(argv: argv, tokenPrefix: tokenPrefix)
        case .hostKeychain(let item, let tokenPrefix):
            setup = .hostKeychain(service: item.service, tokenPrefix: tokenPrefix)
        case .hostFile(let item, let tokenPrefix):
            setup = .hostFile(path: item.path, tokenPrefix: tokenPrefix)
        }
        let state: SignInWayState
        switch listed.state {
        case .stored: state = .stored
        case .storedInOldSlot: state = .storedInOldSlot
        case .empty: state = .empty
        }
        let slot = RunSignIn.slot(of: listed.credential, way: choice.id)
        return SignInWay(
            credential: listed.credential.slot, id: choice.id, title: choice.title,
            hint: choice.hint, setup: setup, slot: slot,
            header: choice.header, format: choice.format, hosts: listed.credential.hosts,
            state: state, note: choice.isLink ? note(slot) : nil)
    }
}
