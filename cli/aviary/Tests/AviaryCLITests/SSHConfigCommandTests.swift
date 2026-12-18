import AviaryKit
import Foundation
import Testing

@testable import aviary

/// Desktop SSH plan, D4: `aviary ssh-config`.
@Suite(.serialized) struct SSHConfigCommandTests {
    private let runId = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func run(
        _ world: RunWorld, id: String? = nil,
        executable: String? = "/Applications/Aviary.app/bin/aviary"
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["ssh-config", id ?? runId]) as? SSHConfigCommand)
        return await command.perform(
            in: world.context, services: world.services(), executable: executable)
    }

    @Test func theBlockIsExact() async throws {
        let world = try RunWorld()
        world.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
        #expect(try await run(world) == 0)
        let expected = """
            # Aviary run \(runId). Host keys are not checked on purpose: the connection runs
            # over a private channel to Aviary's own virtual machine, and each run makes a new
            # host key.
            Host aviary-\(runId)
                HostName aviary-\(runId)
                User agent
                IdentityFile /data/ssh/id_ed25519
                IdentitiesOnly yes
                StrictHostKeyChecking no
                UserKnownHostsFile /dev/null
                LogLevel ERROR
                ForwardAgent no
                ForwardX11 no
                ClearAllForwardings yes
                PermitLocalCommand no
                IdentityAgent none
                ConnectTimeout 120
                ProxyCommand "/Applications/Aviary.app/bin/aviary" ssh-proxy \(runId)

            """
        #expect(world.stdout == expected)
        #expect(world.stderr.isEmpty)
    }

    @Test func aPathWithASpaceIsQuotedAndAPercentIsDoubled() async throws {
        let world = try RunWorld()
        world.daemon.sshFake {
            $0.keyPath = "/Users/a/Library/Application Support/Aviary/ssh/id_ed25519"
        }
        #expect(try await run(world, executable: "/Users/a/50%/aviary") == 0)
        #expect(
            world.stdout.contains(
                "    IdentityFile \"/Users/a/Library/Application Support/Aviary/ssh/id_ed25519\"\n")
        )
        #expect(world.stdout.contains("ProxyCommand \"/Users/a/50%%/aviary\" ssh-proxy "))
    }

    /// Security negative: nothing that could change the meaning of a configuration line, or of
    /// the shell line of the ProxyCommand, is printed.
    @Test func aRunIdOrPathThatCouldInjectIsRefused() async throws {
        for bad in ["a b", "x\nProxyCommand evil", "run;rm", "$(id)", "a\"b"] {
            let world = try RunWorld()
            world.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
            #expect(try await run(world, id: bad) == 64)
            #expect(world.stdout.isEmpty)
        }
        for badPath in [
            "/tmp/a\"b", "/tmp/a\nb", "/tmp/$(id)", "/tmp/a`id`", "/tmp/a\\b", "relative",
        ] {
            let key = try RunWorld()
            key.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
            #expect(try await run(key, executable: badPath) == 69)
            #expect(key.stdout.isEmpty)
            let path = try RunWorld()
            path.daemon.sshFake { $0.keyPath = badPath }
            #expect(try await run(path) == 69)
            #expect(path.stdout.isEmpty)
        }
        let none = try RunWorld()
        none.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
        #expect(try await run(none, executable: nil) == 69)
        #expect(none.stdout.isEmpty)
    }

    @Test func aDaemonErrorGivesStatus69AndNoBlock() async throws {
        let world = try RunWorld()
        #expect(try await run(world) == 69)
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.hasPrefix("aviary ssh-config: "))
        #expect(world.stderr.contains("no key in the fake"))
    }

    @Test func anUnreachableDaemonGivesStatus69() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["ssh-config", runId]) as? SSHConfigCommand)
        var services = world.services()
        services.launcher = world.launcher(reachable: false)
        let status = await command.perform(
            in: world.context, services: services, executable: "/a/aviary")
        #expect(status == 69)
        #expect(world.stdout.isEmpty)
    }

    /// Desktop SSH plan, D3c: the block for Claude Desktop is `Host aviary` and its proxy takes
    /// the word `desktop`.
    @Test func theDesktopBlockIsHostAviary() async throws {
        let world = try RunWorld()
        world.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
        #expect(try await run(world, id: "desktop") == 0)
        let expected = """
            # Aviary Desktop run. Host keys are not checked on purpose: the connection runs
            # over a private channel to Aviary's own virtual machine, and each run makes a new
            # host key.
            Host aviary
                HostName aviary
                User agent
                IdentityFile /data/ssh/id_ed25519
                IdentitiesOnly yes
                StrictHostKeyChecking no
                UserKnownHostsFile /dev/null
                LogLevel ERROR
                ForwardAgent no
                ForwardX11 no
                ClearAllForwardings yes
                PermitLocalCommand no
                IdentityAgent none
                ConnectTimeout 120
                ProxyCommand "/Applications/Aviary.app/bin/aviary" ssh-proxy desktop

            """
        #expect(world.stdout == expected)
    }
}
