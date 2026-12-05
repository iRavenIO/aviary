import AviaryKit
import AviaryRuns
import Foundation

/// The reply of `signInWays` (wave 14): the ways of an agent's credentials with their state.
/// Built from the store's listing, which holds no secret, so no secret can reach the reply.
enum SignInWayList {
    static func reply(_ credentials: [RunAgentCredential], held: [CredentialSummary])
        -> SignInWaysReply
    {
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
        let found = RunSignIn.ways(credentials, stored: { records[$0] })
        return SignInWaysReply(ways: found.ways.map(way), current: found.current)
    }

    private static func way(_ listed: RunSignIn.Listed) -> SignInWay {
        let choice = listed.choice
        let setup: SignInWaySetup
        switch choice.setup {
        case .paste:
            setup = .paste
        case .hostCommand(let argv, let tokenPrefix):
            setup = .hostCommand(argv: argv, tokenPrefix: tokenPrefix)
        }
        let state: SignInWayState
        switch listed.state {
        case .stored: state = .stored
        case .storedInOldSlot: state = .storedInOldSlot
        case .empty: state = .empty
        }
        return SignInWay(
            credential: listed.credential.slot, id: choice.id, title: choice.title,
            hint: choice.hint, setup: setup,
            slot: RunSignIn.slot(of: listed.credential, way: choice.id),
            header: choice.header, format: choice.format, hosts: listed.credential.hosts,
            state: state)
    }
}
