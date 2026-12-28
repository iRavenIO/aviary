import AviaryKit
import Foundation

/// The fold with a policy: `fold.json`, `locks.json` and `patterns.json`.
enum FoldVectors {
    /// `levels`: each level's name and its tree, as text. `expect` is the answer; a member it
    /// leaves out is empty. The list `run.security.exclude` is always there (contract, 4).
    static func fold(
        _ name: String, _ what: String, policy: String? = nil, _ levels: [(String, String)],
        agentRules: [String] = [], excludes: [String] = [], tree: String, sources: String,
        locked: [String] = [], refused: [(String, String, Bool)] = [], dropped: [String] = [],
        notDisabled: [String] = []
    ) throws -> PolicyVector {
        var input: [String: JSONValue] = [
            "levels": .array(
                try levels.map {
                    .object(["level": .string($0.0), "tree": try VectorJSON.value($0.1)])
                }),
            "agent_rule_ids": VectorJSON.strings(agentRules),
            "built_in_excludes": VectorJSON.strings(excludes),
        ]
        if let policy { input["policy"] = .string(DocumentVectors.head + policy) }
        return PolicyVector(
            name, what, input,
            answer: .object([
                "tree": try VectorJSON.value(tree), "sources": try VectorJSON.value(sources),
                "locked": VectorJSON.strings(locked.sorted()),
                "refused": .array(
                    refused.map {
                        .object([
                            "level": .string($0.0), "key": .string($0.1), "by_policy": .bool($0.2),
                        ])
                    }),
                "dropped": VectorJSON.strings(dropped),
                "not_disabled": VectorJSON.strings(notDisabled),
            ]))
    }

    static func cases() throws -> [PolicyVector] {
        try levels() + limits() + lists() + types()
    }

    /// `run.security.exclude` with nothing in it, as every fold without exclude patterns has it.
    private static let ex = "security: {exclude: []}"
    private static let exFrom = "run.security.exclude: default"

    private static func levels() throws -> [PolicyVector] {
        let all = [
            ("run", "{run: {vm: {cpus: 6}}}"), ("projectAgent", "{run: {vm: {cpus: 5}}}"),
            ("project", "{run: {vm: {cpus: 4}}}"), ("agent", "{run: {vm: {cpus: 3}}}"),
            ("global", "{run: {vm: {cpus: 2}}}"), ("default", "{run: {vm: {cpus: 1}}}"),
        ]
        func each(_ name: String, _ count: Int, _ cpus: Int, _ policy: String?) throws
            -> PolicyVector
        {
            let level = count == 0 ? "policyDefault" : all[all.count - count].0
            return try fold(
                name, "The highest level that sets the key wins", policy: policy,
                Array(all.suffix(max(count, 1))),
                tree: "{run: {vm: {cpus: \(cpus)}, \(ex)}}",
                sources: "{run.vm.cpus: \(level), \(exFrom)}")
        }
        let preset = "defaults: {run: {vm: {cpus: 9}}}\n"
        return [
            try each("default", 1, 1, nil), try each("policy-default", 0, 9, preset),
            try each("global", 2, 2, preset), try each("agent", 3, 3, preset),
            try each("project", 4, 4, preset), try each("project-agent", 5, 5, preset),
            try each("run", 6, 6, preset),
            try fold(
                "force", "A forced value wins over every level, a run's own flag included",
                policy: "force: {run: {vm: {cpus: 7}}}\n", all,
                tree: "{run: {vm: {cpus: 7}, \(ex)}}",
                sources: "{run.vm.cpus: policy, \(exFrom)}", locked: ["run.vm.cpus"]),
            try fold(
                "force-over-preset", "A key forced and preset is forced",
                policy: "force: {run: {vm: {cpus: 7}}}\ndefaults: {run: {vm: {cpus: 9}}}\n", [],
                tree: "{run: {vm: {cpus: 7}, \(ex)}}",
                sources: "{run.vm.cpus: policy, \(exFrom)}", locked: ["run.vm.cpus"]),
            try fold(
                "level-may-not-set", "The Global file may not list ports; no policy is needed",
                [("global", "{run: {ports: [\"3000\"]}}")], tree: "{run: {\(ex)}}",
                sources: "{\(exFrom)}", refused: [("global", "run.ports", false)]),
            try fold(
                "level-named-policy", "A file cannot pass itself off as the policy",
                [("policy", "{failClosed: false}"), ("policyDefault", "{failClosed: false}")],
                tree: "{run: {\(ex)}}", sources: "{\(exFrom)}",
                refused: [("policy", "", false), ("policyDefault", "", false)]),
            try fold(
                "map-merges", "A map merges variable by variable, the forced one wins",
                policy: "force: {run: {env: {TZ: UTC}}}\n",
                [
                    ("project", "{run: {env: {TZ: CET, A: p}}}"),
                    ("run", "{run: {env: {A: r, B: r}}}"),
                ],
                tree: "{run: {env: {TZ: UTC, A: r, B: r}, \(ex)}}",
                sources: "{run.env.TZ: policy, run.env.A: run, run.env.B: run, \(exFrom)}",
                locked: ["run.env.TZ"]),
            try fold(
                "profile-forced", "A forced profile sets its four keys, all locked",
                policy: "force: {run: {profile: strict}}\n",
                [("run", "{run: {network: {mode: open}, filesystem: {mode: direct}}}")],
                tree: """
                    {run: {profile: strict, network: {mode: allowlist}, filesystem: {mode: isolated},
                    guest: {user: agent}, changes: {apply: manual}, \(ex)}}
                    """,
                sources: """
                    {run.profile: policy, run.network.mode: policy, run.filesystem.mode: policy,
                    run.guest.user: policy, run.changes.apply: policy, \(exFrom)}
                    """,
                locked: [
                    "run.profile", "run.network.mode", "run.filesystem.mode", "run.guest.user",
                    "run.changes.apply",
                ]),
            try fold(
                "profile-forced-with-key", "A key beside the profile wins over the profile",
                policy: "force: {run: {profile: strict, network: {mode: blocked}}}\n", [],
                tree: """
                    {run: {profile: strict, network: {mode: blocked}, filesystem: {mode: isolated},
                    guest: {user: agent}, changes: {apply: manual}, \(ex)}}
                    """,
                sources: """
                    {run.profile: policy, run.network.mode: policy, run.filesystem.mode: policy,
                    run.guest.user: policy, run.changes.apply: policy, \(exFrom)}
                    """,
                locked: [
                    "run.profile", "run.network.mode", "run.filesystem.mode", "run.guest.user",
                    "run.changes.apply",
                ]),
            try fold(
                "profile-direct", "The profile direct says nothing about applying changes",
                [("run", "{run: {profile: direct}}")],
                tree: """
                    {run: {profile: direct, network: {mode: open}, filesystem: {mode: direct},
                    guest: {user: agent}, \(ex)}}
                    """,
                sources: """
                    {run.profile: run, run.network.mode: run, run.filesystem.mode: run,
                    run.guest.user: run, \(exFrom)}
                    """),
        ]
    }

    private static func limits() throws -> [PolicyVector] {
        let atMost4 = "allow: {run.vm.cpus: {max: 4}}\n"
        return [
            try fold(
                "limit-kept", "A value inside the limit holds", policy: atMost4,
                [("global", "{run: {vm: {cpus: 4}}}")], tree: "{run: {vm: {cpus: 4}, \(ex)}}",
                sources: "{run.vm.cpus: global, \(exFrom)}"),
            try fold(
                "limit-next-level", "A value outside the limit gives way to the next lower level",
                policy: atMost4,
                [("global", "{run: {vm: {cpus: 2}}}"), ("run", "{run: {vm: {cpus: 8}}}")],
                tree: "{run: {vm: {cpus: 2}, \(ex)}}",
                sources: "{run.vm.cpus: global, \(exFrom)}",
                refused: [("run", "run.vm.cpus", true)]),
            try fold(
                "limit-first-allowed",
                "No allowed value is left, so the first allowed one stands in as a preset",
                policy: "allow: {run.agent.model: [sonnet, opus]}\n",
                [("run", "{run: {agent: {model: haiku}}}")],
                tree: "{run: {agent: {model: sonnet}, \(ex)}}",
                sources: "{run.agent.model: policyDefault, \(exFrom)}",
                refused: [("run", "run.agent.model", true)]),
            try fold(
                "limit-range-first-allowed",
                "Of a range the least, or the most when it has no least",
                policy: "allow: {run.vm.cpus: {min: 2, max: 4}, run.maxMinutes: {max: 60}}\n",
                [("project", "{run: {vm: {cpus: 8}, maxMinutes: 90}}")],
                tree: "{run: {vm: {cpus: 2}, maxMinutes: 60, \(ex)}}",
                sources: "{run.vm.cpus: policyDefault, run.maxMinutes: policyDefault, \(exFrom)}",
                refused: [("project", "run.maxMinutes", true), ("project", "run.vm.cpus", true)]),
            try fold(
                "limit-nobody-asked", "A limit alone sets nothing", policy: atMost4, [],
                tree: "{run: {\(ex)}}", sources: "{\(exFrom)}"),
            try fold(
                "limit-refuses-built-in", "A built-in default outside the limit is refused too",
                policy: atMost4 + "defaults: {run: {vm: {cpus: 3}}}\n",
                [("default", "{run: {vm: {cpus: 8}}}")], tree: "{run: {vm: {cpus: 3}, \(ex)}}",
                sources: "{run.vm.cpus: policyDefault, \(exFrom)}",
                refused: [("default", "run.vm.cpus", true)]),
            try fold(
                "limit-profile-key",
                "A key of a preset profile outside its limit still has the first allowed value",
                policy: "defaults: {run: {profile: direct}}\n"
                    + "allow: {run.network.mode: [agent-mcp, blocked]}\n",
                [],
                tree: "{run: {profile: direct, filesystem: {mode: direct}, "
                    + "network: {mode: agent-mcp}, guest: {user: agent}, \(ex)}}",
                sources: "{run.profile: policyDefault, run.filesystem.mode: policyDefault, "
                    + "run.network.mode: policyDefault, run.guest.user: policyDefault, \(exFrom)}",
                refused: [("policyDefault", "run.network.mode", true)]),
            try fold(
                "limit-forced-profile-key",
                "A value that only a forced profile gives, outside its limit, gives way",
                policy: "force: {run: {profile: direct}}\n"
                    + "allow: {run.network.mode: [blocked]}\n",
                [("run", "{run: {network: {mode: open}}}")],
                tree: "{run: {profile: direct, filesystem: {mode: direct}, "
                    + "network: {mode: blocked}, guest: {user: agent}, \(ex)}}",
                sources: "{run.profile: policy, run.filesystem.mode: policy, "
                    + "run.network.mode: policy, run.guest.user: policy, \(exFrom)}",
                locked: [
                    "run.profile", "run.filesystem.mode", "run.network.mode", "run.guest.user",
                ],
                refused: [("run", "run.network.mode", true), ("policy", "run.network.mode", true)]),
            try fold(
                "limit-by-number", "4.0 is 4", policy: "allow: {run.vm.cpus: [4.0]}\n",
                [("run", "{run: {vm: {cpus: 4}}}")], tree: "{run: {vm: {cpus: 4}, \(ex)}}",
                sources: "{run.vm.cpus: run, \(exFrom)}"),
            try fold(
                "limit-text-is-no-number", "\"4\" is not 4",
                policy: "allow: {run.vm.cpus: [\"4\", 2]}\n",
                [("global", "{run: {vm: {cpus: 4}}}")],
                tree: "{run: {vm: {cpus: \"4\"}, \(ex)}}",
                sources: "{run.vm.cpus: policyDefault, \(exFrom)}",
                refused: [("global", "run.vm.cpus", true)]),
            try fold(
                "limit-profile", "A profile that is not allowed sets none of its keys",
                policy: "allow: {run.profile: [strict]}\n",
                [("run", "{run: {profile: open-network}}")],
                tree: """
                    {run: {profile: strict, network: {mode: allowlist}, filesystem: {mode: isolated},
                    guest: {user: agent}, changes: {apply: manual}, \(ex)}}
                    """,
                sources: """
                    {run.profile: policyDefault, run.network.mode: policyDefault,
                    run.filesystem.mode: policyDefault, run.guest.user: policyDefault,
                    run.changes.apply: policyDefault, \(exFrom)}
                    """,
                refused: [("run", "run.profile", true)]),
            try fold(
                "limit-key-of-profile", "An allowed profile cannot set a key past its own limit",
                policy: "allow: {run.network.mode: [allowlist]}\n",
                [("run", "{run: {profile: open-network}}")],
                tree: """
                    {run: {profile: open-network, network: {mode: allowlist},
                    filesystem: {mode: isolated}, guest: {user: agent}, changes: {apply: manual},
                    \(ex)}}
                    """,
                sources: """
                    {run.profile: run, run.network.mode: policyDefault, run.filesystem.mode: run,
                    run.guest.user: run, run.changes.apply: run, \(exFrom)}
                    """,
                refused: [("run", "run.network.mode", true)]),
            try fold(
                "limit-star", "The rule for one server wins over the rule for all",
                policy:
                    "allow: {mcp.servers.*.way: [\"off\"], mcp.servers.jira.way: [\"off\", copy]}\n",
                [("project", "{mcp: {servers: {jira: {way: copy}, wiki: {way: copy}}}}")],
                tree: "{mcp: {servers: {jira: {way: copy}, wiki: {way: \"off\"}}}, run: {\(ex)}}",
                sources: """
                    {mcp.servers.jira.way: project, mcp.servers.wiki.way: policyDefault, \(exFrom)}
                    """, refused: [("project", "mcp.servers.wiki.way", true)]),
            try fold(
                "governed-agent",
                "A policy that limits the model shuts the ways around it: arguments and variables",
                policy: "allow: {run.agent.model: [opus]}\n",
                [
                    ("default", "{run: {agent: {args: [--built-in]}}}"),
                    (
                        "run",
                        "{run: {agent: {args: [--model, haiku]}, env: {ANTHROPIC_MODEL: haiku, A: b}}}"
                    ),
                ],
                tree: "{run: {agent: {args: []}, env: {A: b}, \(ex)}}",
                sources: "{run.agent.args: run, run.env.A: run, \(exFrom)}",
                refused: [
                    ("run", "run.agent.args[0]", true), ("run", "run.agent.args[1]", true),
                    ("run", "run.env.ANTHROPIC_MODEL", true),
                ]),
            try fold(
                "governed-agent-listed", "Arguments the policy lists still pass",
                policy: "force: {run: {agent: {skipPermissions: false}}}\n"
                    + "allow: {run.agent.args: [--verbose]}\n",
                [
                    ("project", "{run: {agent: {skipPermissions: true}}}"),
                    ("run", "{run: {agent: {args: [--verbose, --yolo]}}}"),
                ],
                tree: "{run: {agent: {args: [--verbose], skipPermissions: false}, \(ex)}}",
                sources: "{run.agent.args: run, run.agent.skipPermissions: policy, \(exFrom)}",
                locked: ["run.agent.skipPermissions"],
                refused: [("run", "run.agent.args[1]", true)]),
        ]
    }

    private static func lists() throws -> [PolicyVector] {
        [
            try fold(
                "add-list", "Forced entries join the others; an equal one becomes the policy's",
                policy: "force: {run: {network: {deny: [a.example, b.example]}}}\n",
                [("run", "{run: {network: {deny: [c.example, a.example]}}}")],
                tree: "{run: {network: {deny: [c.example, a.example, b.example]}, \(ex)}}",
                sources: """
                    {run.network.deny: policy, "run.network.deny[0]": run,
                    "run.network.deny[1]": policy, "run.network.deny[2]": policy, \(exFrom)}
                    """,
                locked: ["run.network.deny", "run.network.deny[1]", "run.network.deny[2]"]),
            try fold(
                "add-list-of-one-level",
                "Of the countries the highest level wins, and forced ones join it",
                policy: "force: {run: {network: {blockCountries: [RU, KP]}}}\n",
                [
                    ("default", "{run: {network: {blockCountries: [KP]}}}"),
                    ("project", "{run: {network: {blockCountries: [IR, RU]}}}"),
                ], tree: "{run: {network: {blockCountries: [IR, RU, KP]}, \(ex)}}",
                sources: "{run.network.blockCountries: policy, \(exFrom)}",
                locked: ["run.network.blockCountries"]),
            try fold(
                "ceiling-list", "Only entries that match a pattern stay",
                policy: "allow: {run.network.allow: {hosts: [\"*.acme.example\"]}}\n",
                [
                    (
                        "project",
                        "{run: {network: {allow: [{id: a, host: git.acme.example}, {id: b, host: x.test}]}}}"
                    )
                ], tree: "{run: {network: {allow: [{id: a, host: git.acme.example}]}, \(ex)}}",
                sources: """
                    {run.network.allow: project, "run.network.allow[0]": project, \(exFrom)}
                    """, refused: [("project", "run.network.allow[1]", true)]),
            try fold(
                "ceiling-list-forced", "Forced entries of such a list join the others",
                policy: "force: {run: {ports: [\"3000\"]}}\n",
                [("project", "{run: {ports: [\"8080\"]}}")],
                tree: "{run: {ports: [\"8080\", \"3000\"], \(ex)}}",
                sources: "{run.ports: policy, \(exFrom)}", locked: ["run.ports"]),
            try fold(
                "ceiling-list-empty", "Every entry refused leaves an empty list, not a preset",
                policy: "allow: {run.ports: [\"3000\"]}\n",
                [("project", "{run: {ports: [\"8080\"]}}")],
                tree: "{run: {ports: [], \(ex)}}", sources: "{run.ports: project, \(exFrom)}",
                refused: [("project", "run.ports[0]", true)]),
            try fold(
                "replace-list", "A forced list of this kind is the list",
                policy: "force: {access: {kinds: [host]}}\n",
                [("global", "{access: {kinds: [host, root]}}")],
                tree: "{access: {kinds: [host]}, run: {\(ex)}}",
                sources: "{access.kinds: policy, \(exFrom)}", locked: ["access.kinds"]),
            try fold(
                "same-id", "A forced rule takes the place of the rule with its id",
                policy: "force: {run: {network: {allow: [{id: git, host: git.acme.example}]}}}\n",
                [
                    (
                        "run",
                        "{run: {network: {allow: [{id: git, host: evil.test}, {id: b, host: b.test}]}}}"
                    )
                ],
                tree: """
                    {run: {network: {allow: [{id: git, host: git.acme.example}, {id: b, host: b.test}]},
                    \(ex)}}
                    """,
                sources: """
                    {run.network.allow: policy, "run.network.allow[0]": policy,
                    "run.network.allow[1]": run, \(exFrom)}
                    """, locked: ["run.network.allow", "run.network.allow[0]"]),
            try fold(
                "disable",
                "A rule is taken away by its id, but not a forced one or the agent's own",
                policy: "force: {run: {network: {allow: [{id: git, host: git.acme.example}]}}}\n",
                [
                    (
                        "default",
                        "{run: {network: {allow: [{id: npm, host: npm.test}, {id: api, host: api.test}]}}}"
                    ),
                    ("project", "{run: {network: {disable: [npm, api, git, none]}}}"),
                ], agentRules: ["api"],
                tree: """
                    {run: {network: {allow: [{id: api, host: api.test}, {id: git, host: git.acme.example}],
                    disable: [npm, api, git, none]}, \(ex)}}
                    """,
                sources: """
                    {run.network.allow: policy, "run.network.allow[0]": default,
                    "run.network.allow[1]": policy, run.network.disable: project,
                    "run.network.disable[0]": project, "run.network.disable[1]": project,
                    "run.network.disable[2]": project, "run.network.disable[3]": project, \(exFrom)}
                    """, locked: ["run.network.allow", "run.network.allow[1]"], dropped: ["npm"],
                notDisabled: ["api", "git"]),
            try fold(
                "built-in-excludes", "The built-in patterns stand first and stay",
                policy: "force: {run: {security: {exclude: [\"*.key\"]}}}\n",
                [("project", "{run: {security: {exclude: [mine]}}}")], excludes: [".env"],
                tree: "{run: {security: {exclude: [.env, mine, \"*.key\"]}}}",
                sources: """
                    {run.security.exclude: policy, "run.security.exclude[0]": default,
                    "run.security.exclude[1]": project, "run.security.exclude[2]": policy}
                    """, locked: ["run.security.exclude", "run.security.exclude[2]"]),
        ]
    }

    private static func types() throws -> [PolicyVector] {
        [
            try fold(
                "value-over-map", "A value cannot take the place of a map",
                [("project", "{run: {env: {A: b}}}"), ("run", "{run: {env: none}}")],
                tree: "{run: {env: {A: b}, \(ex)}}", sources: "{run.env.A: project, \(exFrom)}",
                refused: [("run", "run.env", false)]),
            try fold(
                "forced-map-over-value", "The policy's own map can",
                policy: "force: {run: {env: {A: b}}}\n", [("project", "{run: {env: none}}")],
                tree: "{run: {env: {A: b}, \(ex)}}", sources: "{run.env.A: policy, \(exFrom)}",
                locked: ["run.env.A"], refused: [("project", "run.env", true)]),
            try fold(
                "forced-list-over-value", "A value that is no list is not kept in a forced list",
                policy: "force: {run: {network: {deny: [a.example]}}}\n",
                [("project", "{run: {network: {deny: none}}}")],
                tree: "{run: {network: {deny: [a.example]}, \(ex)}}",
                sources: """
                    {run.network.deny: policy, "run.network.deny[0]": policy, \(exFrom)}
                    """, locked: ["run.network.deny", "run.network.deny[0]"],
                refused: [("project", "run.network.deny", false)]),
            try fold(
                "level-is-a-list", "A level that is no map is left out whole", [("run", "[1]")],
                tree: "{run: {\(ex)}}", sources: "{\(exFrom)}", refused: [("run", "", false)]),
        ]
    }

    // MARK: Locks

    static func locks() throws -> [PolicyVector] {
        let policy =
            DocumentVectors.head + """
                force:
                  run: {profile: strict, network: {deny: [a.example], allow: [{id: a, host: a.example}]}}
                  access: {kinds: [host]}
                defaults: {run: {agent: {effort: low}}}
                allow:
                  run.vm.cpus: {min: 1.5, max: 4.5}
                  run.agent.model: [opus, 4, true]
                  run.ports: ["3000"]
                  mcp.servers.*.way: ["off"]

                """
        func lock(_ name: String, _ what: String, _ key: String, _ answer: String?) throws
            -> PolicyVector
        {
            var value = JSONValue.null
            if let answer, var members = try VectorJSON.value(answer).members {
                members["id"] = .string("acme")
                members["version"] = .number(3)
                value = .object(members)
            }
            return PolicyVector(
                name, what, ["policy": .string(policy), "key": .string(key)], answer: value)
        }
        return [
            try lock("forced", "A forced key is locked", "run.profile", "{locked: true}"),
            try lock(
                "forced-by-profile", "So is a key the forced profile sets", "run.network.mode",
                "{locked: true}"),
            try lock(
                "forced-add-list", "A forced list that adds is not: a person may add to it",
                "run.network.deny", "{locked: false}"),
            try lock(
                "forced-ceiling-list", "Nor is a forced list of allowed things",
                "run.network.allow", "{locked: false}"),
            try lock(
                "forced-replace-list", "A list that replaces is", "access.kinds", "{locked: true}"),
            try lock(
                "preset", "A preset key is known and open", "run.agent.effort", "{locked: false}"),
            try lock(
                "range", "The ends of a range for whole numbers", "run.vm.cpus",
                "{locked: false, minimum: 2, maximum: 4}"),
            try lock(
                "values", "The values of a limit, as text", "run.agent.model",
                "{locked: false, choices: [opus, \"4\", \"true\"]}"),
            try lock("patterns", "Patterns are not shown as a limit", "run.ports", nil),
            try lock(
                "star", "A limit with a free step", "mcp.servers.jira.way",
                "{locked: false, choices: [\"off\"]}"),
            try lock("silent", "A key the policy does not name", "run.vm.memory", nil),
            PolicyVector(
                "no-policy", "No policy", ["key": .string("run.profile")], answer: .null),
        ]
    }

    // MARK: Patterns

    static func patterns() -> [PolicyVector] {
        func one(
            _ name: String, _ what: String, _ pattern: String, _ entry: String, hosts: Bool = false,
            _ answer: Bool
        ) -> PolicyVector {
            var input: [String: JSONValue] = ["pattern": .string(pattern), "entry": .string(entry)]
            if hosts { input["hosts"] = .bool(true) }
            return PolicyVector(name, what, input, answer: .bool(answer))
        }
        return [
            one("exact", "The same text", "a.example", "a.example", true),
            one("exact-other", "Another text", "a.example", "b.example", false),
            one("any", "* matches every entry", "*", "x", true),
            one("any-empty", "but not an empty one", "*", "", false),
            one(
                "subdomain", "A name below the domain", "*.a.example", "x.a.example", hosts: true,
                true),
            one(
                "subdomain-deep", "At any depth", "*.a.example", "x.y.a.example", hosts: true, true),
            one(
                "domain-itself", "Not the domain itself", "*.a.example", "a.example", hosts: true,
                false),
            one(
                "domain-glued", "Not another domain with the same end", "*.a.example", "xa.example",
                hosts: true, false),
            one(
                "empty-label", "Not a name with nothing in front", "*.a.example", ".a.example",
                hosts: true, false),
            one(
                "double-dot", "Not a name with an empty step", "*.a.example", "x..a.example",
                hosts: true, false),
            one("star-inside", "A * elsewhere is text", "a.*.example", "a.b.example", false),
            one("star-alone-domain", "*. names no domain", "*.", "a.", false),
            one("star-twice", "*.*.example names no domain", "*.*.example", "a.b.example", false),
            one(
                "host-case", "Host names ignore case", "*.A.example", "X.a.EXAMPLE", hosts: true,
                true),
            one("text-case", "Other entries do not", "Jira", "jira", false),
            one("folder", "A path below the folder", "/Users/x/", "/Users/x/a/b", true),
            one("folder-itself", "Not the folder itself", "/Users/x/", "/Users/x/", false),
            one("folder-up", "Not a path that walks out", "/Users/x/", "/Users/x/../y", false),
            one("folder-dot", "Not a path with a . step", "/Users/x/", "/Users/x/./y", false),
            one(
                "folder-double-slash", "Not a path with an empty step", "/Users/x/", "/Users/x//y",
                false),
            one(
                "folder-end-slash", "One / at the end is allowed", "/Users/x/", "/Users/x/a/", true),
            one("folder-relative", "A pattern that is not absolute is text", "x/", "x/a", false),
            one(
                "folder-no-slash", "Without the last / it is text", "/Users/x", "/Users/x/a", false),
            one(
                "two-unicode-forms", "Two forms of one letter are the same text", "/U/\u{E9}",
                "/U/e\u{301}", true),
            one("folder-two-forms", "Also in a folder", "/U/\u{E9}/", "/U/e\u{301}/a", true),
            one(
                "mark-after-slash", "A combining mark belongs to the / in front of it", "/U/",
                "/U/\u{301}a", false),
            one(
                "kelvin", "Case is Unicode's, not only that of ASCII", "k.example",
                "\u{212A}.example", hosts: true, true),
            one(
                "dotted-i", "The capital I with a dot is not i", "i.example", "\u{130}.example",
                hosts: true, false),
        ]
    }
}
