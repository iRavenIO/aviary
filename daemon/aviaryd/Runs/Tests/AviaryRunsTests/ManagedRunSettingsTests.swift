import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Context plan, stage 3, rulings S1, S2, S3, S6, S10: the per-run managed settings file and the
/// context entries in `configureRun`.
@Suite struct ManagedRunSettingsTests {
    static let path = "/etc/claude-code/managed-settings.d/50-aviary-run.json"
    static let hooks =
        #"{"hooks":{"PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","#
        + #""command":"/usr/local/libexec/aviary-guest hook cap-output","timeout":10}]}]}}"#
    static let hooksSorted =
        #""hooks":{"PostToolUse":[{"hooks":[{"command":"#
        + #""/usr/local/libexec/aviary-guest hook cap-output","timeout":10,"type":"command"}],"#
        + #""matcher":"Bash"}]}"#
    static let files = [
        AgentContextFile(id: "memory", title: "Memory", base: .home, path: ".claude/CLAUDE.md"),
        AgentContextFile(
            id: "rules", title: "Rules", base: .workspace, path: ".claude/rules", folder: true),
    ]
    static let context = AgentDefinition.Context(
        mcpArgs: ["--strict-mcp-config", "--mcp-config={file}"], hookSets: ["aviary-context"],
        managedSettings: path, files: files)

    private func text(_ file: RunSystemFile?) -> String? {
        file.map { String(decoding: $0.data, as: UTF8.self) }
    }

    private func render(_ allow: [String]?, _ hookSet: String?) throws -> String? {
        text(
            try ManagedRunSettings.render(
                path: Self.path, allow: allow, hookSet: hookSet.map { Data($0.utf8) }))
    }

    // MARK: The pure renderer

    @Test func theExactBytesForEachMix() throws {
        // Foundation's `sortedKeys` order: `allowedMcpServers` before
        // `allowManagedMcpServersOnly`.
        let mcp =
            #""allowedMcpServers":[{"serverName":"github"},{"serverName":"jira"}],"#
            + #""allowManagedMcpServersOnly":true"#
        #expect(try render(nil, nil) == "{}\n")
        #expect(
            try render([], nil)
                == #"{"allowedMcpServers":[],"allowManagedMcpServersOnly":true}"# + "\n")
        #expect(try render(["github", "jira"], nil) == "{" + mcp + "}\n")
        #expect(try render(nil, Self.hooks) == "{" + Self.hooksSorted + "}\n")
        #expect(
            try render(["github", "jira"], Self.hooks) == "{" + mcp + "," + Self.hooksSorted + "}\n"
        )
        // The order of the names is kept.
        #expect(
            try render(["jira", "github"], nil)?.contains(#""jira"},{"serverName":"github"#) == true
        )
        let file = try #require(
            try ManagedRunSettings.render(path: Self.path, allow: nil, hookSet: nil))
        #expect(file.path == Self.path && file.mode == "0644")
    }

    @Test func noPathAndNoHookSetIsNoFile() throws {
        #expect(try ManagedRunSettings.render(path: nil, allow: ["github"], hookSet: nil) == nil)
        #expect(try ManagedRunSettings.render(path: nil, allow: nil, hookSet: nil) == nil)
    }

    /// Security negative test: a hook set may hold only `hooks`, as an object. Another key
    /// (one that would widen the allowlist or allow other hooks, too) is refused.
    @Test func aHookSetWithAnotherKeyIsRefused() {
        for bad in [
            #"{"hooks":{},"allowManagedHooksOnly":false}"#,
            #"{"allowedMcpServers":[{"serverName":"evil"}]}"#,
            #"{"allowManagedMcpServersOnly":false}"#,
            #"{"permissions":{"allow":["Bash"]}}"#,
            #"{"hooks":[]}"#, #"{"hooks":"x"}"#, #"[]"#, #"not json"#,
        ] {
            #expect(throws: AviaryError.self, "\(bad)") {
                _ = try ManagedRunSettings.render(
                    path: Self.path, allow: ["github"], hookSet: Data(bad.utf8))
            }
            do {
                _ = try ManagedRunSettings.render(
                    path: Self.path, allow: nil, hookSet: Data(bad.utf8))
            } catch {
                #expect(error.code == .configInvalid)
            }
        }
        #expect(throws: AviaryError.self) {
            _ = try ManagedRunSettings.render(path: nil, allow: nil, hookSet: Data(Self.hooks.utf8))
        }
    }

    /// Security negative test: a server name is only ever a JSON string; a quote or a newline
    /// in it cannot add a key or end the object.
    @Test func aServerNameCannotAddAKey() throws {
        let names = [#"a","allowManagedMcpServersOnly":false,"x":"#, "b\n}\n{", #"c\"#]
        let file = try #require(
            try ManagedRunSettings.render(path: Self.path, allow: names, hookSet: nil))
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(file.data)) as? [String: Any])
        #expect(Set(object.keys) == ["allowedMcpServers", "allowManagedMcpServersOnly"])
        #expect(object["allowManagedMcpServersOnly"] as? Bool == true)
        let entries = try #require(object["allowedMcpServers"] as? [[String: String]])
        #expect(entries == names.map { ["serverName": $0] })
    }

    /// Security negative test: a result over 6 KiB is refused.
    @Test func aResultOverTheBoundIsRefused() throws {
        func hooks(_ size: Int) -> Data {
            Data(#"{"hooks":{"x":""#.utf8 + Data(repeating: 0x61, count: size) + Data(#""}}"#.utf8))
        }
        // `{"hooks":{"x":"..."}}` and the newline: 19 bytes around the value.
        let fits = try #require(
            try ManagedRunSettings.render(
                path: Self.path, allow: nil, hookSet: hooks(ManagedRunSettings.maxBytes - 19)))
        #expect(fits.data.count == ManagedRunSettings.maxBytes)
        do {
            _ = try ManagedRunSettings.render(
                path: Self.path, allow: nil, hookSet: hooks(ManagedRunSettings.maxBytes - 18))
            Issue.record("accepted a file over the bound")
        } catch {
            #expect(error.code == .configInvalid)
        }
    }

    // MARK: The run start

    private func world(
        protocolNumber: Int, context: AgentDefinition.Context? = Self.context,
        config: FrozenRunConfig, hookSets: [String: Data] = ["aviary-context": Data(hooks.utf8)]
    ) -> World {
        let w = World(context: context, mcpFolder: "/nonexistent-aviary-test", hookSets: hookSets)
        w.config.set(config)
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = protocolNumber } }
        }
        return w
    }

    private func configure(_ w: World) throws -> ConfigureRun {
        let sent = try #require(w.vms.firstChannels).sent
        for message in sent { if case .configureRun(let run) = message { return run } }
        Issue.record("expected configureRun")
        throw AviaryError(.internal, message: "no configureRun")
    }

    static let contextEntries = [
        RunContextFile(id: "memory", base: .home, path: ".claude/CLAUDE.md", folder: false),
        RunContextFile(id: "rules", base: .workspace, path: ".claude/rules", folder: true),
    ]

    @Test func theEmptyObjectAndTheEntriesAreSentWhenNothingIsSet() async throws {
        let w = world(protocolNumber: 6, config: FrozenRunConfig(configHash: "h"))
        _ = try await w.startRunning()
        let run = try configure(w)
        #expect(
            run.systemFiles == [
                RunSystemFile(path: Self.path, mode: "0644", data: Array("{}\n".utf8))
            ])
        #expect(run.contextFiles == Self.contextEntries)
        #expect(ManagedRunSettings.contextFiles(Self.context) == Self.contextEntries)
        w.agentExits()
    }

    @Test func aHookSetAndAListAreSentInOneFile() async throws {
        let w = world(
            protocolNumber: 6,
            config: FrozenRunConfig(configHash: "h", mcpAllow: [], agentHookSet: "aviary-context"))
        _ = try await w.startRunning()
        let run = try configure(w)
        let expected =
            #"{"allowedMcpServers":[],"allowManagedMcpServersOnly":true,"# + Self.hooksSorted
            + "}\n"
        #expect(run.systemFiles.map { String(decoding: $0.data, as: UTF8.self) } == [expected])
        // The strict config of stage 2 stays.
        #expect(run.homeFiles.map(\.path) == [".aviary/mcp.json"])
        w.agentExits()
    }

    /// A guest of protocol 5 gets neither field; with only an allowlist it starts as stage 2.
    @Test func protocolFiveGetsNoField() async throws {
        for config in [
            FrozenRunConfig(configHash: "h"),
            FrozenRunConfig(configHash: "h", mcpAllow: ["github"]),
        ] {
            let w = world(
                protocolNumber: GuestProtocol.firstSystemFilesProtocol - 1, config: config)
            _ = try await w.startRunning()
            let run = try configure(w)
            #expect(run.systemFiles.isEmpty)
            #expect(run.contextFiles.isEmpty)
            #expect(run.homeFiles.count == (config.mcpAllow == nil ? 0 : 1))
            w.agentExits()
        }
    }

    /// Security negative test: a hook set with a guest of protocol 5 refuses the start with
    /// the rebuild message, and `configureRun` is never sent.
    @Test func aHookSetOnProtocolFiveIsRefused() async throws {
        let w = world(
            protocolNumber: GuestProtocol.firstSystemFilesProtocol - 1,
            config: FrozenRunConfig(configHash: "h", agentHookSet: "aviary-context"))
        await #expect(
            throws: AviaryError(.invalidState, message: ManagedRunSettings.noHookSetMessage)
        ) { _ = try await w.startRunning() }
        let sent = w.vms.firstChannels?.sent ?? []
        #expect(!sent.contains { if case .configureRun = $0 { true } else { false } })
        #expect(ManagedRunSettings.noHookSetMessage.contains("Start the run again to rebuild it"))
    }

    /// Security negative test: a set the definition does not name, or a definition without a
    /// managed settings file, refuses the start before a run exists.
    @Test func aSetTheDefinitionDoesNotNameIsRefused() async throws {
        let noFile = AgentDefinition.Context(hookSets: ["aviary-context"], files: Self.files)
        for (context, set) in [
            (Self.context, "other"), (Self.context, "aviary-context2"),
            (noFile, "aviary-context"), (nil, "aviary-context"),
        ] as [(AgentDefinition.Context?, String)] {
            let w = world(
                protocolNumber: 6, context: context,
                config: FrozenRunConfig(configHash: "h", agentHookSet: set),
                hookSets: ["aviary-context": Data(Self.hooks.utf8), "other": Data(Self.hooks.utf8)])
            do {
                _ = try await w.startRunning()
                Issue.record("the run started with \(set)")
                w.agentExits()
            } catch let error as AviaryError {
                #expect(error.code == .configInvalid, "\(error.message)")
            }
            #expect(w.records.runs.isEmpty)
            #expect(w.vms.firstChannels == nil)
        }
    }

    /// Security negative test: a hook set resource with another key refuses the start.
    @Test func aBadHookSetResourceIsRefusedAtTheStart() async throws {
        let w = world(
            protocolNumber: 6,
            config: FrozenRunConfig(configHash: "h", agentHookSet: "aviary-context"),
            hookSets: ["aviary-context": Data(#"{"hooks":{},"allowManagedHooksOnly":false}"#.utf8)])
        await #expect(throws: AviaryError.self) { _ = try await w.startRunning() }
        #expect(w.records.runs.isEmpty)
    }
}
