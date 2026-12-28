import AviaryKit
import Foundation

/// The gate: `gate.json`. Every change to a living run and every write of a file asks it.
enum GateVectors {
    /// The policy most cases ask.
    static let policy =
        DocumentVectors.head + """
            force:
              run:
                profile: strict
                keepRunning: false
                ports: ["3000"]
                network:
                  deny: [paste.example]
                  allow: [{id: git, host: git.acme.example}]
              access: {kinds: [host, port]}
              features: {browser: false}
            defaults:
              run: {agent: {effort: low}}
              features: {memory: false}
            allow:
              run.vm.cpus: {max: 4}
              run.agent.model: [opus, sonnet]
              run.network.tlsPassthrough: {hosts: ["*.acme.example"]}
              run.filesystem.volumes: {paths: [/Users/x/]}
              mcp.servers.*.way: ["off", copy]
              features.containers: [false]
              access.answers: [once]
              run.agent.args: [--verbose]

            """

    private static func ask(
        _ name: String, _ what: String, _ question: String, _ input: String = "{}",
        policy: String? = policy, answer: JSONValue
    ) throws -> PolicyVector {
        var members = try VectorJSON.value(input).members ?? [:]
        members["ask"] = .string(question)
        if let policy { members["policy"] = .string(policy) }
        return PolicyVector(name, what, members, answer: answer)
    }

    private static func yes(
        _ name: String, _ what: String, _ question: String, _ input: String,
        policy: String? = policy
    ) throws -> PolicyVector {
        try ask(
            name, what, question, input, policy: policy, answer: .object(["allowed": .bool(true)]))
    }

    private static func no(
        _ name: String, _ what: String, _ question: String, _ input: String, key: String?,
        policy: String? = policy
    ) throws -> PolicyVector {
        var answer: [String: JSONValue] = ["allowed": .bool(false)]
        if let key { answer["key"] = .string(key) }
        return try ask(name, what, question, input, policy: policy, answer: .object(answer))
    }

    static func cases() throws -> [PolicyVector] {
        try values() + files() + entries() + rest()
    }

    private static func values() throws -> [PolicyVector] {
        [
            try no(
                "set-forced", "Another value for a forced key", "set",
                "{key: run.profile, value: open-network}", key: "run.profile"),
            try yes(
                "set-forced-same", "The forced value itself", "set",
                "{key: run.profile, value: strict}"),
            try no(
                "set-key-of-forced-profile", "A key the forced profile sets", "set",
                "{key: run.network.mode, value: open}", key: "run.network.mode"),
            try no(
                "set-stricter-than-forced",
                "A forced value is the value: a stricter one is refused",
                "set", "{key: run.network.mode, value: blocked}", key: "run.network.mode"),
            try yes(
                "remove-forced", "Taking a key out of a file never opens it", "set",
                "{key: run.profile}"),
            try no(
                "set-null", "Nothing is a value too", "set", "{key: run.keepRunning, value: null}",
                key: "run.keepRunning"),
            try yes(
                "set-inside-limit", "A number in the range", "set", "{key: run.vm.cpus, value: 4}"),
            try no(
                "set-outside-limit", "A number above it", "set", "{key: run.vm.cpus, value: 5}",
                key: "run.vm.cpus"),
            try no(
                "set-text-in-range", "Text in a range", "set", "{key: run.vm.cpus, value: \"4\"}",
                key: "run.vm.cpus"),
            try no(
                "set-value-not-listed", "A model that is not listed", "set",
                "{key: run.agent.model, value: haiku}", key: "run.agent.model"),
            try yes(
                "set-value-listed", "A model that is", "set", "{key: run.agent.model, value: opus}"),
            try no(
                "set-value-other-case", "Words are compared with their case", "set",
                "{key: run.agent.model, value: Opus}", key: "run.agent.model"),
            try no(
                "set-star", "A key with a free step", "set",
                "{key: mcp.servers.jira.way, value: connect}", key: "mcp.servers.jira.way"),
            try yes(
                "set-preset", "A preset key is open", "set", "{key: run.agent.effort, value: max}"),
            try yes(
                "set-silent", "A key the policy does not name", "set",
                "{key: run.vm.memory, value: 64 GB}"),
            try no(
                "set-section", "A map is checked key by key", "set",
                "{key: run, value: {vm: {cpus: 2}, network: {mode: open}}}", key: "run.network.mode"
            ),
            try no(
                "set-map-to-value", "A value in the place of a map with a forced key", "set",
                "{key: run.network, value: 1}", key: "run.network"),
            try yes(
                "set-forced-add-list",
                "A list that adds may be written; the fold keeps the forced entries",
                "set", "{key: run.network.deny, value: []}"),
            try no(
                "set-forced-replace-list", "A list that replaces may not", "set",
                "{key: access.kinds, value: [host, port, root]}", key: "access.kinds"),
            try no(
                "set-pattern-list", "One entry outside the patterns", "set",
                "{key: run.network.tlsPassthrough, value: [a.acme.example, b.test]}",
                key: "run.network.tlsPassthrough[1]"),
            try no(
                "set-pattern-list-to-value", "A value where a list belongs", "set",
                "{key: run.network.tlsPassthrough, value: a.acme.example}",
                key: "run.network.tlsPassthrough"),
            try yes(
                "set-no-policy", "Without a policy everything passes", "set",
                "{key: run.profile, value: full-access}", policy: nil),
        ]
    }

    private static func files() throws -> [PolicyVector] {
        [
            try yes(
                "file-fine", "A file inside the policy", "file",
                "{value: {schema: 1, kind: Global, run: {vm: {cpus: 2}, profile: strict}}}"),
            try no(
                "file-forced", "A file that sets a forced key to another value", "file",
                "{value: {schema: 1, kind: Global, features: {browser: true}}}",
                key: "features.browser"),
            try no(
                "file-agent-section", "The run section of one agent is checked as run", "file",
                "{value: {schema: 1, kind: Project, agents: {codex: {run: {network: {mode: open}}}}}}",
                key: "run.network.mode"),
            try yes(
                "file-no-policy", "Without a policy", "file", "{value: {run: {profile: direct}}}",
                policy: nil),
            try no(
                "write-policy-file", "Aviary writes no policy", "write_file",
                "{target: /root/a/policy.yaml, policy_paths: [/root/a/policy.yaml]}", key: nil,
                policy: nil),
            try no(
                "write-policy-file-other-case", "In any case", "write_file",
                "{target: /root/a/POLICY.yaml, policy_paths: [/root/a/policy.yaml]}", key: nil,
                policy: nil),
            try no(
                "write-policy-name-elsewhere", "And no file of that name in any folder",
                "write_file", "{target: /link/policy.yaml, policy_paths: [/root/a/policy.yaml]}",
                key: nil, policy: nil),
            try yes(
                "write-other-file", "Another file", "write_file",
                "{target: /root/a/config.yaml, policy_paths: [/root/a/policy.yaml]}", policy: nil),
        ]
    }

    private static func entries() throws -> [PolicyVector] {
        let blocked = DocumentVectors.head + "force: {run: {network: {mode: blocked}}}\n"
        let hosts =
            DocumentVectors.head + "allow: {run.network.allow: {hosts: [\"*.acme.example\"]}}\n"
        let held =
            DocumentVectors.head
            + "force: {run: {profile: direct}}\nallow: {run.network.mode: [blocked]}\n"
        return [
            try yes(
                "held-profile-set", "A forced profile's key has the value its limit holds it to",
                "set", "{key: run.network.mode, value: blocked}", policy: held),
            try no(
                "held-profile-set-other", "The profile's own value is outside the limit", "set",
                "{key: run.network.mode, value: open}", key: "run.network.mode", policy: held),
            try no(
                "held-profile-rule-add", "No rule where the held mode is blocked", "add_rule",
                "{host: x.test}", key: "run.network.mode", policy: held),
            try yes("rule-add", "A new rule beside forced ones", "add_rule", "{host: x.test}"),
            try no(
                "rule-add-blocked", "No rule under a forced mode blocked", "add_rule",
                "{host: x.test}", key: "run.network.mode", policy: blocked),
            try no(
                "rule-add-outside", "A host outside the patterns", "add_rule", "{host: x.test}",
                key: "run.network.allow", policy: hosts),
            try yes(
                "rule-add-inside", "A host inside them, in another case", "add_rule",
                "{host: GIT.Acme.Example}", policy: hosts),
            try no(
                "rule-remove-forced", "A forced rule stays", "remove_rule", "{id: git}",
                key: "run.network.allow"),
            try yes("rule-remove-other", "Another one goes", "remove_rule", "{id: npm}"),
            try yes(
                "rule-remove-other-case", "Ids are compared with their case", "remove_rule",
                "{id: GIT}"),
            try no(
                "entry-replace-list", "No entry joins a forced list that replaces", "add_entry",
                "{key: access.kinds, value: root}", key: "access.kinds"),
            try yes(
                "entry-forced-ceiling", "One joins a forced list of allowed things", "add_entry",
                "{key: run.ports, value: \"8080\"}"),
            try no(
                "entry-outside", "A folder outside the patterns", "add_entry",
                "{key: run.filesystem.volumes, value: /Users/y/a}", key: "run.filesystem.volumes"),
            try no(
                "entry-walks-out", "A folder that walks out of them", "add_entry",
                "{key: run.filesystem.volumes, value: /Users/x/../y}",
                key: "run.filesystem.volumes"),
            try no(
                "entry-without-subject", "A map with no host has nothing to match", "add_entry",
                "{key: run.filesystem.volumes, value: {path: /Users/x/a}}",
                key: "run.filesystem.volumes"),
        ]
    }

    private static func rest() throws -> [PolicyVector] {
        func feature(
            _ name: String, _ what: String, _ input: String, _ on: Bool, bare: Bool = false
        )
            throws -> PolicyVector
        {
            try ask(name, what, "feature", input, policy: bare ? nil : policy, answer: .bool(on))
        }
        func kind(_ name: String, _ what: String, _ input: String, _ on: Bool, bare: Bool = false)
            throws -> PolicyVector
        {
            try ask(
                name, what, "access_kind", input, policy: bare ? nil : policy, answer: .bool(on))
        }
        return [
            try feature("feature-forced-off", "Forced off", "{feature: browser}", false),
            try feature(
                "feature-forced-off-setting-on", "Whatever the settings say",
                "{feature: browser, effective: {features: {browser: true}}}", false),
            try feature(
                "feature-limited-off", "On is not an allowed value", "{feature: containers}", false),
            try feature("feature-silent", "Not named: on", "{feature: contextFiles}", true),
            try feature(
                "feature-preset", "A preset counts through the folded settings, not by itself",
                "{feature: memory}", true),
            try feature(
                "feature-preset-folded", "And there it does",
                "{feature: memory, effective: {features: {memory: false}}}", false),
            try feature(
                "feature-own-setting", "The person's own setting turns it off without a policy",
                "{feature: memory, effective: {features: {memory: false}}}", false, bare: true),
            try feature(
                "feature-no-policy", "Nothing said: on", "{feature: browser}", true, bare: true),
            try kind(
                "kind-forced-list", "In the forced list, with no folded settings",
                "{kind: host}", true),
            try kind("kind-not-in-forced-list", "Not in it", "{kind: root}", false),
            try kind(
                "kind-folded-list", "The folded list decides when it is there",
                "{kind: port, effective: {access: {kinds: [host]}}}", false),
            try kind("kind-no-policy", "No list anywhere", "{kind: ssh}", true, bare: true),
            try ask(
                "answers", "Deny is always an answer", "access_answers", "{}",
                answer: VectorJSON.strings(["deny", "once"])),
            try ask(
                "answers-folded", "The folded list and the patterns both hold", "access_answers",
                "{effective: {access: {answers: [session, project]}}}",
                answer: VectorJSON.strings(["deny"])),
            try ask(
                "answers-no-policy", "Every answer", "access_answers", "{}", policy: nil,
                answer: VectorJSON.strings(["deny", "once", "project", "session"])),
            try ask(
                "arguments", "Arguments of a run flag the policy does not list",
                "refused_arguments", "{arguments: [--verbose, --model, haiku]}",
                answer: VectorJSON.strings(["--model", "haiku"])),
            try ask(
                "arguments-free", "A policy that leaves the agent alone refuses none",
                "refused_arguments", "{arguments: [--model, haiku]}",
                policy: DocumentVectors.head, answer: .array([])),
            try ask(
                "offered", "The values a person may still choose, in their order", "offered",
                "{key: run.agent.model, values: [haiku, sonnet, opus]}",
                answer: VectorJSON.strings(["sonnet", "opus"])),
            try ask(
                "offered-free", "A key with no limit", "offered",
                "{key: run.agent.effort, values: [low, max]}",
                answer: VectorJSON.strings(["low", "max"])),
        ]
    }
}
