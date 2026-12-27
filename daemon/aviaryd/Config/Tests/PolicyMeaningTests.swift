import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The values of a policy are checked when it is read (ADR 0011): a value no
/// run could start with makes the policy invalid, and one without effect gives a warning.
@Suite struct PolicyMeaningTests {
    private static let path = "/test/.aviary/policy.yaml"

    private func load(_ body: String) -> PolicyState {
        let text = "schema: 1\nkind: Policy\nid: acme\nversion: 3\n" + body
        // The bytes are given, so nothing is read from the disk.
        return PolicySource(personPath: Self.path, fileSystem: LocalConfigFileSystem())
            .read(Self.path, source: .person, notices: [], given: .contents(Data(text.utf8)))
    }

    private func faults(_ body: String) -> [Diagnostic] {
        guard case .invalid(_, let found, _) = load(body) else { return [] }
        return found
    }

    /// Each is refused at its own key, and the message says what is allowed.
    @Test(arguments: [
        ("force: {run: {guest: {user: root}}}", "force.run.guest.user", "\"root\"", "agent"),
        ("force: {run: {profile: full-access}}", "force.run.profile", "\"full-access\"", "strict"),
        ("force: {run: {changes: {apply: automatic}}}", "force.run.changes.apply", "", "manual"),
        ("force: {security: {canaries: true}}", "force.security.canaries", "true", "false"),
        ("force: {image: {base: debian-12}}", "force.image.base", "debian-12", "ubuntu-24.04"),
        ("force: {run: {ports: [\"80\"]}}", "force.run.ports[0]", "\"80\"", "1024"),
        (
            "force: {run: {network: {allowPrivate: [8.8.8.0/24]}}}",
            "force.run.network.allowPrivate[0]", "8.8.8.0/24", "10.0.0.0/8"
        ),
        (
            "force: {run: {network: {allow: [{id: a, host: localhost}]}}}",
            "force.run.network.allow[0].host", "localhost", "host name"
        ),
        (
            "force: {run: {network: {allow: [{id: a, host: 10.0.0.1}]}}}",
            "force.run.network.allow[0].host", "10.0.0.1", "not an address"
        ),
        (
            "force: {run: {network: {allow: [{id: a, host: API.example.com}]}}}",
            "force.run.network.allow[0].host", "API.example.com", "lowercase"
        ),
        (
            "force: {run: {network: {tlsPassthrough: [\"*.com\"]}}}",
            "force.run.network.tlsPassthrough[0]", "*.com", "*.example.com"
        ),
        (
            "force: {run: {network: {tlsPassthrough: [a.example], "
                + "allow: [{id: a, host: a.example, methods: [GET]}]}}}",
            "force.run.network.allow[0].host", "a.example", "tlsPassthrough"
        ),
        (
            "force: {run: {network: {blockCountries: [KP, ZZ]}}}",
            "force.run.network.blockCountries[1]", "ZZ", "ISO 3166"
        ),
        (
            "force: {image: {build: {network: {mode: open}}}}", "force.image.build.network.mode",
            "open", "allowlist"
        ),
        (
            "force: {image: {build: {network: {mode: blocked}}}}",
            "force.image.build.network.mode", "blocked", "allowlist"
        ),
        (
            "force: {image: {build: {network: {allow: [{id: a, host: a.example, credential: b}]}}}}",
            "force.image.build.network.allow[0].credential", "", "credential"
        ),
    ])
    func aValueNoRunCanStartWithIsRefused(
        _ body: String, _ key: String, _ value: String, _ allowed: String
    ) throws {
        let found = faults(body + "\n")
        #expect(found.map(\.keyPath) == [key], "\(found)")
        let fault = try #require(found.first)
        #expect(value.isEmpty || fault.problem.contains(value), "\(fault.problem)")
        #expect((fault.problem + " " + (fault.hint ?? "")).contains(allowed), "\(fault)")
        #expect(fault.line > 4 && fault.filePath == Self.path)
    }

    /// Runs start with these today, so the policy stays in force and says what is wrong.
    @Test(arguments: [
        ("defaults: {run: {guest: {user: root}}}", "defaults.run.guest.user"),
        ("defaults: {run: {ports: [\"80\"]}}", "defaults.run.ports[0]"),
        ("force: {run: {network: {mode: allowlist, quic: false}}}", "force.run.network.quic"),
        (
            "force: {run: {filesystem: {mode: direct}, changes: {apply: manual}}}",
            "force.run.changes.apply"
        ),
        ("force: {vm: {freeSpacePauseGB: 9}}", "force.vm.freeSpacePauseGB"),
        (
            "force: {run: {network: {allow: [{id: a, host: a.example}, {id: a, host: b.example}]}}}",
            "force.run.network.allow[1].id"
        ),
        ("allow: {run.vm.cpus: [four, 4]}", "allow.run.vm.cpus"),
        ("allow: {run.vm.cpus: [four]}", "allow.run.vm.cpus"),
        ("allow: {run.network.mode: [closed]}", "allow.run.network.mode"),
        ("allow: {run.env: [none]}", "allow.run.env"),
        ("allow: {mcp.servers.*.way: [none]}", "allow.mcp.servers.*.way"),
        ("allow: {run.guest.user: [root]}", "allow.run.guest.user"),
        (
            "defaults: {run: {network: {allow: [{id: a, host: localhost}]}}}",
            "defaults.run.network.allow[0].host"
        ),
        (
            "defaults: {run: {network: {blockCountries: [ZZ]}}}",
            "defaults.run.network.blockCountries[0]"
        ),
        (
            "defaults: {image: {build: {network: {mode: open}}}}",
            "defaults.image.build.network.mode"
        ),
        ("allow: {run.vm.cpus: {min: 0, max: 4}}", "allow.run.vm.cpus"),
    ])
    func aValueWithoutEffectIsAWarning(_ body: String, _ key: String) throws {
        guard case .active(let policy) = load(body + "\n") else {
            Issue.record("refused: \(faults(body + "\n"))")
            return
        }
        #expect(policy.notices.map(\.keyPath) == [key], "\(policy.notices)")
        #expect(policy.notices.allSatisfy { $0.severity == .warning })
    }

    /// Nothing is said about these.
    @Test(arguments: [
        "force: {run: {guest: {user: agent}, network: {mode: allowlist}, changes: {apply: manual}}}",
        "allow: {run.vm.cpus: [2, 4.0], run.vm.memory: [8 GB]}",
        "allow: {run.vm.cpus: {min: 1, max: 1000}, mcp.servers.*.way: [\"off\", copy]}",
        "allow: {run.agent.model: [opus], agents.*.enabled: [false], image.base: [ubuntu-24.04]}",
        "allow: {run.guest.user: [agent, root]}",
    ])
    func aSoundPolicyHasNoNotice(_ body: String) throws {
        guard case .active(let policy) = load(body + "\n") else {
            Issue.record("refused: \(faults(body + "\n"))")
            return
        }
        #expect(policy.notices.isEmpty, "\(policy.notices)")
    }
}
