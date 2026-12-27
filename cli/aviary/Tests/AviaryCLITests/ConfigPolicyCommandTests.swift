import AviaryConfig
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

/// `aviary config policy`, the policy marks of `config show --origins` and `config validate` on
/// a Policy file. The system place is moved into the sandbox.
@Suite struct ConfigPolicyCommandTests {
    static let none = ["AVIARY_SYSTEM_POLICY": ""]

    static let policy = """
        {"schema": 1, "kind": "Policy", "id": "acme", "version": 3,
         "force": {"run": {"network": {"recordBodies": true}}},
         "defaults": {"run": {"profile": "strict"}}}
        """

    @Test func noPolicyIsSaid() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "policy", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == "No policy.\n")
    }

    /// A test run without its own override reads no system policy.
    @Test func aTestRunNeverReadsTheRealSystemPolicy() throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let context = CLIContext(
            homeDirectory: sandbox.home, currentDirectory: sandbox.home,
            environment: CLISandbox.environment([:]), physicalMemory: 1 << 30,
            temporaryDirectory: sandbox.temporary, writeOutput: { _ in }, writeError: { _ in },
            readLine: { nil })
        #expect(ConfigSession.systemPolicyPath(in: context) == nil)
    }

    @Test func ownPolicyIsShownWithItsDigest() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(Self.policy, to: sandbox.root + "/policy.yaml")
        let result = await sandbox.run(
            ["config", "policy", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.contains("Source: own"))
        #expect(result.output.contains("Path: ~/.aviary/policy.yaml"))
        #expect(result.output.contains("Id: acme"))
        #expect(result.output.contains("Version: 3"))
        let digest = result.output.split(separator: "\n").first { $0.hasPrefix("SHA-384: ") }
        #expect(digest?.dropFirst(9).count == 96)
    }

    @Test func theServerInForceAndItsSourceAreShown() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let arguments = ["config", "server", "--root", sandbox.root]
        let standard = await sandbox.run(arguments, environment: Self.none)
        #expect(standard.status == ExitStatus.valid)
        #expect(standard.output.contains("Server: " + ServerDefaults.address + "\n"))
        #expect(standard.output.contains("Source: the default"))
        try sandbox.write(
            "schema: 1\nkind: Global\nserver:\n  address: https://mine.example\n",
            to: sandbox.root + "/config.yaml")
        let own = await sandbox.run(arguments, environment: Self.none)
        #expect(own.output.contains("Server: https://mine.example\nSource: your settings"))
        #expect(own.output.contains("Sign-in required: no"))
    }

    private func shown(
        _ answer: ConfigCommand.Policy.DaemonAnswer
    ) async throws -> (status: Int32, output: String, error: String) {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let output = Mutex("")
        let error = Mutex("")
        let context = CLIContext(
            homeDirectory: sandbox.home, currentDirectory: sandbox.home,
            environment: CLISandbox.environment([:]), physicalMemory: 1 << 30,
            temporaryDirectory: sandbox.temporary,
            writeOutput: { text in output.withLock { $0 += text } },
            writeError: { text in error.withLock { $0 += text } }, readLine: { nil })
        let command = try ConfigCommand.Policy.parse(["--root", sandbox.root])
        let status = await command.perform(in: context, daemon: { answer })
        return (status, output.withLock { $0 }, error.withLock { $0 })
    }

    @Test func theServersPolicyNamesEachDocumentAndCleansItsWords() async throws {
        let result = try await shown(
            .reply(
                ServerPolicyReply(
                    server: "https://a.example", id: "acme", version: 3,
                    documents: [
                        PolicyDocumentEntry(
                            source: "server", id: "ac\u{1b}[2Jme", version: 3, sha384: "s1",
                            fetchedAt: 1_000_000),
                        PolicyDocumentEntry(source: "person", id: "mine", version: 1, sha384: "m1"),
                    ], rules: ["force run.vm.cpus: 2"])))
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.contains("Version: 3") && result.output.contains("Id: mine"))
        #expect(result.output.contains("Fetched: 1970-01-01"))
        #expect(result.output.contains("force run.vm.cpus: 2"))
        #expect(!result.output.contains("\u{1b}"))
        #expect(!result.output.contains("Version: 0"))
    }

    @Test func aRefusalOfTheServersPolicyExitsNonzero() async throws {
        let result = try await shown(
            .reply(ServerPolicyReply(unreadable: true, refusal: "No new run can start.")))
        #expect(result.status == ExitStatus.invalid)
        #expect(result.error.contains("No new run can start."))
        #expect(!result.output.contains("No policy."))
    }

    @Test func aDaemonThatDoesNotRunIsSaid() async throws {
        let result = try await shown(.unavailable("not running"))
        #expect(result.output.contains("does not run"))
    }

    @Test func aTestHomeIsNeverAskedOfTheRealDaemon() throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let context = CLIContext(
            homeDirectory: sandbox.home, currentDirectory: sandbox.home,
            environment: CLISandbox.environment([:]), physicalMemory: 1 << 30,
            temporaryDirectory: sandbox.temporary, writeOutput: { _ in }, writeError: { _ in },
            readLine: { nil })
        #expect(
            !ConfigCommand.Policy.daemonServes(ConfigRoot(path: sandbox.root), context: context))
    }

    @Test func invalidPolicyExitsNonzero() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(
            #"{"schema": 1, "kind": "Policy", "id": "acme"}"#, to: sandbox.root + "/policy.yaml")
        let result = await sandbox.run(
            ["config", "policy", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.invalid)
        #expect(result.error.contains("is not valid"))
    }

    @Test func showMarksPolicyValuesAndLocks() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(Self.policy, to: sandbox.root + "/policy.yaml")
        let result = await sandbox.run(
            ["config", "show", "--origins", "--root", sandbox.root], in: sandbox.webAppFolder,
            environment: Self.none)
        #expect(result.status == ExitStatus.valid, "\(result.error)")
        #expect(result.output.contains("POLICY DEFAULT"))
        let forced = result.output.split(separator: "\n").first {
            $0.contains("recordBodies")
        }
        #expect(forced?.contains("POLICY") == true && forced?.contains("locked") == true)
    }

    @Test func validateChecksAPolicyFileByPath() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let good = sandbox.folder + "/acme-policy.yaml"
        try sandbox.write(Self.policy, to: good)
        let ok = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, good], environment: Self.none)
        #expect(ok.status == ExitStatus.valid, "\(ok.output)")
        let bad = sandbox.folder + "/bad-policy.yaml"
        try sandbox.write(
            Self.policy.replacingOccurrences(of: #""version": 3"#, with: #""version": 0"#),
            to: bad)
        let refused = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, bad], environment: Self.none)
        #expect(refused.status == ExitStatus.invalid)
        // A value no run could start with is refused; one without effect is a warning.
        for (body, status, words) in [
            (#""guest": {"user": "root"}"#, ExitStatus.invalid, "force.run.guest.user"),
            (
                #""network": {"mode": "allowlist", "quic": false}"#, ExitStatus.valid,
                "force.run.network.quic"
            ),
        ] {
            try sandbox.write(
                #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 1, "force": {"run": {"#
                    + body + "}}}", to: bad)
            let checked = await sandbox.run(
                ["config", "validate", "--root", sandbox.root, bad], environment: Self.none)
            #expect(checked.status == status, "\(checked.output)")
            #expect(checked.output.contains(words), "\(checked.output)")
            #expect(!checked.output.contains("No problems"))
        }
        // A file of another kind behaves as before.
        let other = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, sandbox.globalPath],
            environment: Self.none)
        #expect(other.status == ExitStatus.valid)
    }
}
