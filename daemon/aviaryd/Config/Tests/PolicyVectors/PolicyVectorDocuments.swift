import AviaryKit
import CryptoKit
import Foundation

/// The documents: `documents.json`.
enum DocumentVectors {
    static let head = "schema: 1\nkind: Policy\nid: acme\nversion: 3\n"

    private static func valid(
        _ name: String, _ what: String, _ text: String, id: String = "acme", version: Int = 3,
        force: String = "{}", defaults: String = "{}", allow: String = "[]", fillTo: Int? = nil,
        warnings: [String] = []
    ) throws -> PolicyVector {
        var data = Data(text.utf8)
        // Some readers of JSON take a byte order mark at the start of a text away.
        var input: [String: JSONValue] =
            text.unicodeScalars.first == "\u{FEFF}"
            ? ["base64": .string(data.base64EncodedString())] : ["text": .string(text)]
        if let fillTo {
            input["fill_to"] = .number(Double(fillTo))
            data.append(Data(repeating: 0x23, count: fillTo - data.count))
        }
        let digest = SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var answer: [String: JSONValue] = [
            "valid": .bool(true), "sha384": .string(digest),
            "policy": .object([
                "id": .string(id), "version": .number(Double(version)),
                "force": try VectorJSON.value(force),
                "defaults": try VectorJSON.value(defaults),
                "allow": try VectorJSON.value(allow),
            ]),
        ]
        if !warnings.isEmpty { answer["warnings"] = VectorJSON.strings(warnings.sorted()) }
        return PolicyVector(name, what, input, answer: .object(answer))
    }

    private static func refused(
        _ name: String, _ what: String, _ text: String, at step: String, _ keys: String...,
        fillTo: Int? = nil
    ) -> PolicyVector {
        var input: [String: JSONValue] = ["text": .string(text)]
        if let fillTo { input["fill_to"] = .number(Double(fillTo)) }
        return PolicyVector(name, what, input, answer: refusal(step, keys))
    }

    private static func refused(
        _ name: String, _ what: String, bytes: [UInt8]
    ) -> PolicyVector {
        PolicyVector(
            name, what, ["base64": .string(Data(bytes).base64EncodedString())],
            answer: refusal("yaml", [""]))
    }

    private static func refusal(_ step: String, _ keys: [String]) -> JSONValue {
        .object([
            "valid": .bool(false), "step": .string(step), "keys": VectorJSON.strings(keys.sorted()),
        ])
    }

    static func cases() throws -> [PolicyVector] {
        try good() + shapes() + sections() + limits() + hostile() + refusedValues()
            + warnings()
    }

    /// Rule 7: a forced value no run of this version can start with.
    private static func refusedValues() -> [PolicyVector] {
        func many(_ count: Int, _ entry: (Int) -> String) -> String {
            (0..<count).map(entry).joined(separator: ", ")
        }
        let ports = many(17) { "\"\(3000 + $0)\"" }
        let addresses = many(257) { "10.0.\($0 / 256).\($0 % 256)" }
        let tcp = "[{id: a, host: a.example, protocol: tcp, port: 5432}]"
        let forced: [(name: String, what: String, value: String, key: String)] = [
            ("profile", "The profile full-access", "run: {profile: full-access}", "run.profile"),
            ("apply", "Automatic apply", "run: {changes: {apply: automatic}}", "run.changes.apply"),
            (
                "review", "Review at turn end", "run: {changes: {review: turn-end}}",
                "run.changes.review"
            ),
            (
                "limits", "A limit of automatic apply",
                "run: {changes: {limits: {maxFiles: 5}}}", "run.changes.limits"
            ),
            ("quic", "QUIC", "run: {network: {quic: true}}", "run.network.quic"),
            (
                "install-scripts", "No install scripts",
                "run: {network: {registry: {installScripts: false}}}",
                "run.network.registry.installScripts"
            ),
            (
                "cooldown", "A package cooldown", "run: {network: {registry: {cooldownDays: 1}}}",
                "run.network.registry.cooldownDays"
            ),
            (
                "import-settings", "Import of the settings of the Mac",
                "run: {agent: {importSettings: true}}", "run.agent.importSettings"
            ),
            ("canaries", "Canary files", "security: {canaries: true}", "security.canaries"),
            (
                "pause-on-canary", "A pause on a canary", "security: {pauseOnCanary: true}",
                "security.pauseOnCanary"
            ),
            (
                "unknown-agent", "An agent Aviary does not bring",
                "agents: {other: {enabled: true}}", "agents.other.enabled"
            ),
            ("image-base", "Another base image", "image: {base: debian-12}", "image.base"),
            ("image-users", "A user of the image", "image: {users: [{name: dev}]}", "image.users"),
            (
                "rule-tcp", "A rule for TCP", "run: {network: {allow: \(tcp)}}",
                "run.network.allow[0].protocol"
            ),
            (
                "build-rule-tcp", "A rule for TCP in a build",
                "image: {build: {network: {allow: \(tcp)}}}",
                "image.build.network.allow[0].protocol"
            ),
            (
                "host-localhost", "A rule for the Mac or the machine itself",
                "run: {network: {allow: [{id: a, host: localhost}]}}", "run.network.allow[0].host"
            ),
            (
                "host-address", "A rule for an address",
                "run: {network: {allow: [{id: a, host: 10.0.0.1}]}}", "run.network.allow[0].host"
            ),
            (
                "host-upper-case", "A host in capitals",
                "run: {network: {allow: [{id: a, host: API.example.com}]}}",
                "run.network.allow[0].host"
            ),
            (
                "host-star-one-label", "Every name below a public suffix",
                "run: {network: {allow: [{id: a, host: \"*.com\"}]}}", "run.network.allow[0].host"
            ),
            (
                "rule-id-reserved", "An id Aviary keeps for itself",
                "run: {network: {allow: [{id: mac-loopback-1, host: a.example}]}}",
                "run.network.allow[0].id"
            ),
            (
                "rule-method", "A method a rule cannot name",
                "run: {network: {allow: [{id: a, host: a.example, methods: [GET, TRACE]}]}}",
                "run.network.allow[0].methods"
            ),
            (
                "bypass-star-one-label", "No inspection below a public suffix",
                "run: {network: {tlsPassthrough: [\"*.com\"]}}", "run.network.tlsPassthrough[0]"
            ),
            (
                "bypass-of-a-limited-rule", "The limits of the rule could not hold",
                "run: {network: {tlsPassthrough: [\"*.a.example\"], "
                    + "allow: [{id: a, host: b.a.example, methods: [GET]}]}}",
                "run.network.allow[0].host"
            ),
            (
                "country-unknown", "ZZ is no country",
                "run: {network: {blockCountries: [KP, ZZ]}}", "run.network.blockCountries[1]"
            ),
            (
                "build-mode-open", "A build takes only allowlist",
                "image: {build: {network: {mode: open}}}", "image.build.network.mode"
            ),
            (
                "build-mode-blocked", "A build takes only allowlist",
                "image: {build: {network: {mode: blocked}}}", "image.build.network.mode"
            ),
            (
                "build-rule-credential", "A build never gets a credential",
                "image: {build: {network: {allow: [{id: a, host: a.example, credential: b}]}}}",
                "image.build.network.allow[0].credential"
            ),
            (
                "addresses-many", "257 addresses",
                "run: {network: {blockAddresses: [\(addresses)]}}",
                "run.network.blockAddresses"
            ),
            (
                "volumes-many", "Nine folders",
                "run: {filesystem: {volumes: [\(many(9) { "/v\($0)" })]}}", "run.filesystem.volumes"
            ),
            (
                "mcp-allow-many", "33 names of MCP servers",
                "run: {agent: {mcp: {allow: [\(many(33) { "s\($0)" })]}}}", "run.agent.mcp.allow"
            ),
            (
                "mcp-servers-many", "33 MCP servers",
                "mcp: {servers: {\(many(33) { "s\($0): {way: copy}" })}}", "mcp.servers"
            ),
            (
                "mcp-hosts-many", "33 hosts of one MCP server",
                "mcp: {servers: {a: {way: copy, hosts: [\(many(33) { "h\($0).example" })]}}}",
                "mcp.servers.a.hosts"
            ),
            (
                "private-public", "A public range in allowPrivate",
                "run: {network: {allowPrivate: [10.0.0.0/8, 8.8.8.0/24]}}",
                "run.network.allowPrivate[1]"
            ),
            (
                "address-leading-zero", "An address with a leading zero",
                "run: {network: {blockAddresses: [010.0.0.1]}}", "run.network.blockAddresses[0]"
            ),
            (
                "volumes-nested", "A folder inside another one",
                "run: {filesystem: {volumes: [/a/b, /a/b/c]}}", "run.filesystem.volumes[1]"
            ),
            ("ports-many", "Seventeen ports", "run: {ports: [\(ports)]}", "run.ports"),
            ("port-low", "A port of the Mac below 1024", "run: {ports: [\"80\"]}", "run.ports[0]"),
            (
                "port-twice", "One port of the Mac twice",
                "run: {ports: [\"3000\", \"3000:80\"]}", "run.ports[1]"
            ),
        ]
        return forced.map {
            refused(
                "forced-" + $0.name, $0.what, head + "force: {\($0.value)}\n", at: "meaning",
                "force." + $0.key)
        } + [
            refused(
                "forced-rule-path", "** in the middle of a path: the schema knows it",
                head + "force: {run: {network: {allow: "
                    + "[{id: a, host: a.example, paths: [\"/**/x\"]}]}}}\n",
                at: "schema", "force.run.network.allow[0].paths[0]")
        ]
    }

    /// The policy is valid, and the program warns at these keys.
    private static func warnings() throws -> [PolicyVector] {
        func forced(
            _ name: String, _ what: String, _ value: String, _ keys: String...
        ) throws -> PolicyVector {
            try valid(name, what, head + "force: \(value)\n", force: value, warnings: keys)
        }
        func preset(
            _ name: String, _ what: String, _ value: String, _ keys: String...
        ) throws -> PolicyVector {
            try valid(name, what, head + "defaults: \(value)\n", defaults: value, warnings: keys)
        }
        return [
            try preset(
                "preset-user", "A preset stops only the run that uses it",
                "{run: {guest: {user: root}}}", "defaults.run.guest.user"),
            try preset(
                "preset-two", "Every such preset is named",
                "{run: {profile: full-access, ports: [\"80\"]}, image: {base: debian-12}}",
                "defaults.run.profile", "defaults.run.ports[0]", "defaults.image.base"),
            try preset(
                "preset-network", "A host, a country and a mode of a build no run or build takes",
                "{run: {network: {allow: [{id: a, host: localhost}], blockCountries: [ZZ]}}, "
                    + "image: {build: {network: {mode: open}}}}",
                "defaults.run.network.allow[0].host", "defaults.run.network.blockCountries[0]",
                "defaults.image.build.network.mode"),
            try forced(
                "quic-beside-allowlist", "It does nothing in this mode",
                "{run: {network: {mode: allowlist, quic: false}}}", "force.run.network.quic"),
            try forced(
                "quic-beside-profile", "The profile gives the mode",
                "{run: {profile: strict, network: {quic: false}}}", "force.run.network.quic"),
            try forced(
                "quic-beside-open", "Here it means something",
                "{run: {network: {mode: open, quic: false}}}"),
            try forced(
                "apply-beside-direct", "Nothing is applied with Direct mount",
                "{run: {filesystem: {mode: direct}, changes: {apply: manual}}}",
                "force.run.changes.apply"),
            try forced(
                "free-space-turned", "The start mark is below the pause mark",
                "{vm: {freeSpaceStartGB: 6, freeSpacePauseGB: 8}}", "force.vm.freeSpaceStartGB"),
            try forced(
                "free-space-one-mark", "A start mark that is not written counts as 5",
                "{vm: {freeSpacePauseGB: 9}}", "force.vm.freeSpacePauseGB"),
            try forced(
                "rule-id-twice", "The later rule holds",
                "{run: {network: {allow: [{id: a, host: a.example}, {id: a, host: b.example}]}}}",
                "force.run.network.allow[1].id"),
            try valid(
                "limit-one-value-fits", "A value the key does not take, beside one it takes",
                head + "allow: {run.vm.cpus: [four, 4]}\n",
                allow: "[{key: run.vm.cpus, values: [four, 4]}]", warnings: ["allow.run.vm.cpus"]),
            try valid(
                "limit-range-from-zero", "A refused key would fall back to 0",
                head + "allow: {run.vm.cpus: {min: 0, max: 4}}\n",
                allow: "[{key: run.vm.cpus, min: 0, max: 4}]", warnings: ["allow.run.vm.cpus"]),
            try valid(
                "limit-range-to-many", "The upper end is no value of the key, and is never used",
                head + "allow: {run.vm.cpus: {min: 1, max: 100000}}\n",
                allow: "[{key: run.vm.cpus, min: 1, max: 100000}]"),
            try valid(
                "limit-looser-built-in",
                "blocked, or the built-in value open: allowlist gives way to open",
                head + "allow: {run.network.mode: [open, blocked]}\n",
                allow: "[{key: run.network.mode, values: [open, blocked]}]",
                warnings: ["allow.run.network.mode"]),
            try valid(
                "limit-looser-built-in-last",
                "The order does not help where the built-in value is allowed",
                head + "allow: {run.network.mode: [blocked, open]}\n",
                allow: "[{key: run.network.mode, values: [blocked, open]}]",
                warnings: ["allow.run.network.mode"]),
            try valid(
                "limit-looser-first",
                "The built-in value is outside, and the first value is not the strictest",
                head + "allow: {run.restart: [always, never]}\n",
                allow: "[{key: run.restart, values: [always, never]}]",
                warnings: ["allow.run.restart"]),
            try valid(
                "limit-strictest-first", "The strictest value stands in",
                head + "allow: {run.restart: [never, always]}\n",
                allow: "[{key: run.restart, values: [never, always]}]"),
            try valid(
                "limit-nothing-stricter-outside", "Every stricter value is allowed",
                head + "allow: {run.network.mode: [open, allowlist, blocked]}\n",
                allow: "[{key: run.network.mode, values: [open, allowlist, blocked]}]"),
            try valid(
                "limit-one-value", "There is no choice",
                head + "allow: {run.network.mode: [open]}\n",
                allow: "[{key: run.network.mode, values: [open]}]"),
            try valid(
                "limit-without-an-order", "No value of the key is known to be stricter",
                head + "allow: {run.agent.effort: [high, low]}\n",
                allow: "[{key: run.agent.effort, values: [high, low]}]"),
            try valid(
                "limit-range-looser",
                "More free space is stricter, and 100 gives way to the built-in 5",
                head + "allow: {vm.freeSpaceStartGB: {max: 50}}\n",
                allow: "[{key: vm.freeSpaceStartGB, max: 50}]",
                warnings: ["allow.vm.freeSpaceStartGB"]),
            try valid(
                "limit-range-looser-bound", "The built-in value is outside, and min stands in",
                head + "allow: {vm.freeSpaceStartGB: {min: 10, max: 50}}\n",
                allow: "[{key: vm.freeSpaceStartGB, min: 10, max: 50}]",
                warnings: ["allow.vm.freeSpaceStartGB"]),
            try valid(
                "limit-range-open-above", "No stricter value is outside",
                head + "allow: {vm.freeSpaceStartGB: {min: 10}}\n",
                allow: "[{key: vm.freeSpaceStartGB, min: 10}]"),
            try valid(
                "limit-range-lower", "Less is stricter, and the built-in 120 stands in for 10",
                head + "allow: {access.answerTimeoutSeconds: {min: 30, max: 300}}\n",
                allow: "[{key: access.answerTimeoutSeconds, min: 30, max: 300}]",
                warnings: ["allow.access.answerTimeoutSeconds"]),
            try valid(
                "limit-looser-with-a-preset", "The policy says itself what stands in",
                head + "defaults: {run: {network: {mode: open}}}\n"
                    + "allow: {run.network.mode: [open, blocked]}\n",
                defaults: "{run: {network: {mode: open}}}",
                allow: "[{key: run.network.mode, values: [open, blocked]}]"),
        ]
    }

    private static func good() throws -> [PolicyVector] {
        [
            try valid("smallest", "The four members a policy must have", head),
            try valid(
                "json", "JSON is YAML",
                #"{"schema": 1, "kind": "Policy", "id": "a", "version": 1, "force": {"failClosed": true}}"#,
                id: "a", version: 1, force: "{failClosed: true}"),
            try valid(
                "each-section", "A value forced, one preset and one limited",
                head + "force: {run: {profile: strict}}\ndefaults: {run: {vm: {cpus: 2}}}\n"
                    + "allow: {run.vm.memory: [8 GB, 16 GB]}\n",
                force: "{run: {profile: strict}}", defaults: "{run: {vm: {cpus: 2}}}",
                allow: "[{key: run.vm.memory, values: [8 GB, 16 GB]}]"),
            try valid(
                "every-kind-of-value", "A switch, a number, a text, a list, a map and a rule",
                head
                    + """
                    force:
                      failClosed: false
                      log: {heartbeatSeconds: 15}
                      run:
                        env: {TZ: UTC}
                        network:
                          mode: allowlist
                          deny: ["*.paste.example"]
                          allow: [{id: git, host: git.acme.example, port: 443, methods: [GET, POST]}]

                    """,
                force: """
                    {failClosed: false, log: {heartbeatSeconds: 15}, run: {env: {TZ: UTC}, network:
                    {mode: allowlist, deny: ["*.paste.example"], allow: [{id: git, host:
                    git.acme.example, port: 443, methods: [GET, POST]}]}}}
                    """),
            try valid(
                "whole-number-as-float", "3.0 is the whole number 3",
                "schema: 1\nkind: Policy\nid: acme\nversion: 3.0\n"),
            try valid(
                "leading-zero-is-decimal", "010 is ten, not eight",
                "schema: 1\nkind: Policy\nid: acme\nversion: 010\n", version: 10),
            try valid(
                "byte-order-mark", "A mark in front of the text is no part of it",
                "\u{FEFF}" + head),
            try valid(
                "empty-sections", "A section may be there and empty",
                head + "force: {}\ndefaults: {}\nallow: {}\n"),
            try valid(
                "forced-and-preset", "A key may be forced and preset",
                head
                    + "force: {run: {vm: {cpus: 4}}}\ndefaults: {run: {vm: {cpus: 2}}}\n",
                force: "{run: {vm: {cpus: 4}}}", defaults: "{run: {vm: {cpus: 2}}}"),
            try valid(
                "one-agent", "The one agent key a policy may name",
                head + "force: {agents: {codex: {enabled: false}}}\n",
                force: "{agents: {codex: {enabled: false}}}"),
            refused(
                "value-of-a-later-version", "A value no run of this version could start with",
                head + "force: {run: {guest: {user: root}}}\n", at: "meaning",
                "force.run.guest.user"),
            try valid(
                "at-the-size-limit", "1 MiB is allowed", head, fillTo: 1_048_576),
        ]
    }

    private static func shapes() throws -> [PolicyVector] {
        [
            refused("empty-file", "No bytes at all", "", at: "schema", ""),
            refused("a-list", "The file is a list", "- 1\n", at: "schema", ""),
            refused(
                "no-id", "The id is missing", "schema: 1\nkind: Policy\nversion: 1\n",
                at: "schema", ""),
            refused(
                "no-version", "The version is missing", "schema: 1\nkind: Policy\nid: a\n",
                at: "schema", ""),
            refused(
                "version-zero", "A version starts at 1",
                "schema: 1\nkind: Policy\nid: a\nversion: 0\n", at: "schema", "version"),
            refused(
                "version-text", "A version in quotes is text",
                "schema: 1\nkind: Policy\nid: a\nversion: \"1\"\n", at: "schema", "version"),
            refused(
                "id-capital", "An id has lower case letters, digits and -",
                "schema: 1\nkind: Policy\nid: Acme\nversion: 1\n", at: "schema", "id"),
            refused(
                "id-too-long", "An id has at most 63 characters",
                "schema: 1\nkind: Policy\nid: " + String(repeating: "a", count: 64)
                    + "\nversion: 1\n", at: "schema", "id"),
            refused(
                "other-kind", "Another kind of file",
                "schema: 1\nkind: Global\nid: a\nversion: 1\n", at: "schema", "kind"),
            refused(
                "unknown-member", "A fourth section", head + "deny: {}\n", at: "schema", "deny"),
            refused(
                "unknown-key", "A key that does not exist",
                head
                    + "force: {run: {network: {mood: open}}}\n", at: "schema",
                "force.run.network.mood"),
            refused(
                "wrong-type", "Text where a number belongs",
                head + "force: {run: {vm: {cpus: four}}}\n", at: "schema", "force.run.vm.cpus"),
            refused(
                "yes-is-text", "yes is not a switch",
                head + "force: {failClosed: yes}\n", at: "schema", "force.failClosed"),
            refused(
                "unknown-word", "A mode that does not exist",
                head + "force: {run: {network: {mode: closed}}}\n", at: "schema",
                "force.run.network.mode"),
            refused(
                "out-of-range", "A heartbeat below its minimum",
                head + "force: {log: {heartbeatSeconds: 14}}\n", at: "schema",
                "force.log.heartbeatSeconds"),
            refused(
                "null-value", "A key with no value",
                head + "force: {run: {vm: {cpus: }}}\n", at: "schema", "force.run.vm.cpus"),
            refused(
                "null-section", "A section with no value", head + "force:\n", at: "schema", "force"),
            refused(
                "two-faults", "Every fault of a step is named",
                head + "force: {failClosed: 1, run: {profile: loose}}\n", at: "schema",
                "force.failClosed", "force.run.profile"),
        ]
    }

    private static func sections() throws -> [PolicyVector] {
        [
            refused(
                "preference-forced", "The person's own setting is forced",
                head + "force: {app: {menuBarIcon: false}}\n", at: "meaning",
                "force.app.menuBarIcon"),
            refused(
                "preference-preset", "The person's own setting is preset",
                head + "defaults: {advanced: {logLevel: debug}}\n", at: "meaning",
                "defaults.advanced.logLevel"),
            refused(
                "preference-limited", "The person's own setting is limited",
                head + "allow: {app.menuBarIcon: [true]}\n", at: "meaning",
                "allow.app.menuBarIcon"),
            refused(
                "agent-run-forced", "The run section of one agent is not a policy's",
                head + "force: {agents: {codex: {run: {vm: {cpus: 1}}}}}\n", at: "schema",
                "force.agents.codex.run"),
            refused(
                "agent-run-limited", "The run section of one agent in allow",
                head + "allow: {agents.codex.run.vm.cpus: [1]}\n", at: "meaning",
                "allow.agents.codex.run.vm.cpus"),
            refused(
                "empty-map-forced", "A section with nothing in it sets no key",
                head + "force: {run: {network: {}}}\n", at: "meaning", "force.run.network"),
            refused(
                "forced-and-limited", "A key is in force or in allow",
                head + "force: {run: {vm: {cpus: 2}}}\nallow: {run.vm.cpus: {max: 4}}\n",
                at: "meaning", "allow.run.vm.cpus"),
            refused(
                "forced-and-limited-by-star", "* names the same key",
                head + "force: {mcp: {servers: {jira: {way: \"off\"}}}}\n"
                    + "allow: {mcp.servers.*.way: [copy]}\n", at: "meaning",
                "allow.mcp.servers.*.way"),
            refused(
                "preset-not-allowed", "A preset value outside the limit",
                head + "defaults: {run: {vm: {cpus: 8}}}\nallow: {run.vm.cpus: {max: 4}}\n",
                at: "meaning", "defaults.run.vm.cpus"),
            refused(
                "preset-entry-not-allowed", "One entry of a preset list outside the limit",
                head + "defaults: {run: {network: {tlsPassthrough: [a.example, b.test]}}}\n"
                    + "allow: {run.network.tlsPassthrough: [\"*.example\", a.example]}\n",
                at: "meaning", "defaults.run.network.tlsPassthrough"),
        ]
    }

    private static func limits() throws -> [PolicyVector] {
        [
            try valid(
                "limit-values", "A set of values", head + "allow: {run.profile: [strict]}\n",
                allow: "[{key: run.profile, values: [strict]}]"),
            try valid(
                "limit-range", "Both ends, one end, and equal ends",
                head + "allow: {run.vm.cpus: {min: 1, max: 4}, run.maxMinutes: {max: 60}, "
                    + "log.heartbeatSeconds: {min: 30, max: 30}}\n",
                allow: "[{key: run.vm.cpus, min: 1, max: 4}, {key: run.maxMinutes, max: 60}, "
                    + "{key: log.heartbeatSeconds, min: 30, max: 30}]"),
            try valid(
                "limit-patterns", "Patterns as a list, and under each of the three names",
                head
                    + "allow: {run.ports: [\"3000\"], run.network.allow: {hosts: [\"*.a.example\"]}, "
                    + "run.filesystem.volumes: {paths: [/Users/x/]}, run.agent.mcp.allow: "
                    + "{names: [jira]}}\n",
                allow: "[{key: run.ports, patterns: [\"3000\"]}, {key: run.network.allow, "
                    + "patterns: [\"*.a.example\"]}, {key: run.filesystem.volumes, patterns: "
                    + "[/Users/x/]}, {key: run.agent.mcp.allow, patterns: [jira]}]"),
            try valid(
                "limit-replace-lists", "The three lists that replace and still take patterns",
                head + "allow: {access.kinds: [host], access.answers: [once], "
                    + "run.agent.args: [--verbose]}\n",
                allow: "[{key: access.kinds, patterns: [host]}, {key: access.answers, patterns: "
                    + "[once]}, {key: run.agent.args, patterns: [--verbose]}]"),
            try valid(
                "limit-empty-patterns", "No pattern: no entry is allowed",
                head + "allow: {run.ports: []}\n", allow: "[{key: run.ports, patterns: []}]"),
            try valid(
                "limit-star", "A key with a free step",
                head + "allow: {mcp.servers.*.way: [\"off\", copy]}\n",
                allow: "[{key: mcp.servers.*.way, values: [\"off\", copy]}]"),
            try valid(
                "limit-value-of-another-type", "A limit none of whose values the key takes",
                head + "allow: {run.vm.cpus: [four]}\n",
                allow: "[{key: run.vm.cpus, values: [four]}]", warnings: ["allow.run.vm.cpus"]),
            try valid(
                "limit-word-no-key-takes", "It bars the key: runs that do not use it start",
                head + "allow: {run.env: [none], mcp.servers.*.way: [none]}\n",
                allow: "[{key: run.env, values: [none]}, {key: mcp.servers.*.way, values: [none]}]",
                warnings: ["allow.run.env", "allow.mcp.servers.*.way"]),
            try valid(
                "limit-only-values-no-run-takes", "The key takes root, and no run starts with it",
                head + "allow: {run.guest.user: [root]}\n",
                allow: "[{key: run.guest.user, values: [root]}]",
                warnings: ["allow.run.guest.user"]),
            refused(
                "limit-unknown-key", "A limit on a key that does not exist",
                head + "allow: {run.network.mood: [open]}\n", at: "meaning",
                "allow.run.network.mood"),
            refused(
                "limit-on-a-section", "A limit on a section",
                head + "allow: {run.network: [open]}\n", at: "meaning", "allow.run.network"),
            refused(
                "limit-empty-step", "A key path with an empty step",
                head + "allow: {run..profile: [strict]}\n", at: "meaning", "allow.run..profile"),
            refused(
                "limit-no-values", "An empty set of values",
                head + "allow: {run.profile: []}\n", at: "meaning", "allow.run.profile"),
            refused(
                "limit-list-in-values", "A list among the values",
                head + "allow: {run.profile: [[strict]]}\n", at: "meaning", "allow.run.profile"),
            refused(
                "limit-null-in-values", "Nothing among the values",
                head + "allow: {run.profile: [strict, ~]}\n", at: "meaning", "allow.run.profile"),
            refused(
                "limit-plain-value", "One value without a list",
                head + "allow: {run.profile: strict}\n", at: "meaning", "allow.run.profile"),
            refused(
                "limit-range-on-text", "A range on a key that is no number",
                head + "allow: {run.vm.memory: {max: 8}}\n", at: "meaning", "allow.run.vm.memory"),
            refused(
                "limit-range-turned", "The least is above the most",
                head + "allow: {run.vm.cpus: {min: 4, max: 2}}\n", at: "meaning",
                "allow.run.vm.cpus"),
            refused(
                "limit-range-of-text", "An end that is no number",
                head + "allow: {run.vm.cpus: {max: \"4\"}}\n", at: "meaning",
                "allow.run.vm.cpus.max"),
            refused(
                "limit-empty-range", "Neither end",
                head + "allow: {run.vm.cpus: {}}\n", at: "meaning", "allow.run.vm.cpus"),
            refused(
                "limit-range-and-more", "A range with a third member",
                head + "allow: {run.vm.cpus: {max: 4, step: 2}}\n", at: "meaning",
                "allow.run.vm.cpus"),
            refused(
                "limit-add-list", "A list that only adds takes no limit",
                head + "allow: {run.network.deny: [a.example]}\n", at: "meaning",
                "allow.run.network.deny"),
            refused(
                "limit-patterns-on-a-value", "Patterns on a key that is no list",
                head + "allow: {run.profile: {names: [strict]}}\n", at: "meaning",
                "allow.run.profile"),
            refused(
                "limit-empty-pattern", "An empty pattern",
                head + "allow: {run.ports: [\"\"]}\n", at: "meaning", "allow.run.ports"),
            refused(
                "limit-number-as-pattern", "A pattern is text",
                head + "allow: {run.ports: [3000]}\n", at: "meaning", "allow.run.ports"),
        ]
    }

    private static func hostile() throws -> [PolicyVector] {
        let deep = { (count: Int) in
            head + "allow: {run.profile: " + String(repeating: "[", count: count)
                + String(repeating: "]", count: count) + "}\n"
        }
        return [
            refused(
                "repeated-member", "Two versions", head + "version: 9\n", at: "yaml", "version"),
            refused(
                "repeated-key", "A forced key twice, the open value last",
                head + "force: {run: {profile: strict, profile: full-access}}\n", at: "yaml",
                "force.run.profile"),
            refused(
                "repeated-key-quoted", "The same key with and without quotes",
                head + "force: {failClosed: true, \"failClosed\": false}\n", at: "yaml",
                "force.failClosed"),
            refused(
                "repeated-key-escaped", "The same key, once with an escape",
                head + "force: {failClosed: true, \"fail\\x43losed\": false}\n", at: "yaml",
                "force.failClosed"),
            refused(
                "repeated-limit", "Two limits for one key",
                head + "allow: {run.vm.cpus: {max: 2}, run.vm.cpus: {max: 64}}\n", at: "yaml",
                "allow[\"run.vm.cpus\"]"),
            refused(
                "repeated-variable", "The same variable name in two Unicode forms",
                head + "force: {run: {env: {\"\\u00E9\": a, \"e\\u0301\": b}}}\n", at: "yaml",
                "force.run.env.\u{E9}"),
            refused(
                "anchor", "An anchor", head + "defaults: &a {run: {profile: strict}}\n", at: "yaml",
                ""),
            refused(
                "alias", "An alias", head + "force: *a\n", at: "yaml", ""),
            refused("own-tag", "A tag of its own", head + "force: !own {}\n", at: "yaml", "force"),
            refused(
                "two-documents", "Two documents in one file", head + "---\n" + head, at: "yaml", ""),
            refused("not-yaml", "A bracket that never closes", head + "force: {\n", at: "yaml", ""),
            refused(
                "a-list-as-key", "A list as a key", head + "force: {[a]: 1}\n", at: "yaml", "force"),
            refused(
                "number-too-large", "A whole number above 2^53",
                "schema: 1\nkind: Policy\nid: a\nversion: 9007199254740993\n", at: "yaml", "version"
            ),
            refused("too-deep", "More than 64 levels", deep(70), at: "yaml", ""),
            refused("far-too-deep", "3000 levels", deep(3000), at: "yaml", ""),
            refused(
                "too-large", "One byte more than 1 MiB", head, at: "yaml", "", fillTo: 1_048_577),
            refused(
                "not-utf-8", "A Latin-1 letter in a comment",
                bytes: Array(head.utf8) + [0x23, 0xE9, 0x0A]),
            refused(
                "utf-16", "The file in UTF-16",
                bytes: [0xFF, 0xFE] + head.utf8.flatMap { [$0, 0] }),
            refused(
                "surrogate", "A half of a surrogate pair",
                bytes: Array(head.utf8) + [0x23, 0xED, 0xA0, 0x80, 0x0A]),
            refused(
                "overlong", "A slash in two bytes",
                bytes: Array(head.utf8) + [0x23, 0xC0, 0xAF, 0x0A]),
            refused(
                "zero-byte", "A zero byte in a value",
                "schema: 1\nkind: Policy\nid: a\u{0}b\nversion: 1\n", at: "yaml", ""),
            refused(
                "id-with-line-end", "An id with a line end behind it",
                "schema: 1\nkind: Policy\nid: \"acme\\n\"\nversion: 1\n", at: "schema", "id"),
        ]
    }
}
