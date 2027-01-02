import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import Foundation

/// `run.maxModelCalls`. `av-proxy` counts the calls and refuses the one past the limit, and the run
/// then ends as a Stop ends it. Every program of the run shares the count.
enum RunModelCalls {
    /// The member of `runs.stats` that says the run reached its limit, with the limit.
    static let member = "modelCallLimit"

    /// The hosts on which the gateway knows a call to a model by its address. They are
    /// `modelPaths` of `av-proxy`.
    static let hosts = ["api.anthropic.com", "api.openai.com", "chatgpt.com"]

    /// The limit under a policy with a highest value, when no file sets one: that value.
    static func policyCalls(_ policy: PolicyDocument?) throws(AviaryError) -> Int? {
        let path = KeyPath(keys: "run", "maxModelCalls")
        guard let rule = policy?.allowRule(for: path) else { return nil }
        if case .range(_, nil) = rule.form { return nil }
        return try PolicyChoice.number(policy, path, want: nil)
    }

    /// Refuses a run with a limit whose calls nobody could count: the gateway does not read what
    /// goes to a host of `run.network.tlsPassthrough`.
    static func refuseUnread(_ bypass: [String]) throws(AviaryError) {
        for pattern in bypass {
            guard let host = hosts.first(where: { BypassList.overlaps(pattern, $0) }) else {
                continue
            }
            throw AviaryError(
                .configInvalid,
                message: "run.maxModelCalls sets a limit, and run.network.tlsPassthrough has "
                    + "\(pattern). The calls to \(host) could not be counted. Remove one of the two."
            )
        }
    }

    /// The limit the run reached, or nil when something else ended it.
    static func reached(_ run: Run) -> Int? {
        guard case .object(let stats)? = run.stats, case .int(let calls)? = stats[member]
        else { return nil }
        return Int(exactly: calls)
    }

    static func reason(_ calls: Int) -> String {
        "it reached its limit of \(calls) model \(calls == 1 ? "call" : "calls")"
    }
}
