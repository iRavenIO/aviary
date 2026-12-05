import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C45: `run.context.size` reaches the agent's command line through the definition's
/// `sizeArgs`, as one argv entry formatted by the daemon, and a value that fails the check never
/// reaches the records or the VM.
@Suite struct RunContextSizeTests {
    static let context = AgentDefinition.Context(
        windows: [
            .init(model: "*", tokens: 200_000, autoCompact: 200_000),
            .init(model: "*[1m]", tokens: 1_000_000, autoCompact: 400_000),
        ],
        sizeArgs: ["--autocompact", "{size}"], sizeRange: 150_000...900_000)

    private func world(_ context: AgentDefinition.Context? = Self.context) -> World {
        World(modelOptions: RunAgentModelTests.options, context: context)
    }

    private func contextStats(_ w: World) -> RecordJSON? {
        guard case .object(let stats)? = w.onlyRun?.stats else { return nil }
        return stats["context"]
    }

    /// Starts a run that must be refused, and checks that nothing was recorded or booted.
    private func expectRefused(
        _ w: World, code: AviaryError.Code, request: StartRunRequest? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await w.coordinator.start(request ?? w.request()) { _ in }
            Issue.record("the run started", sourceLocation: sourceLocation)
            w.agentExits()
        } catch let error as AviaryError {
            #expect(error.code == code, sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected \(error)", sourceLocation: sourceLocation)
        }
        #expect(w.records.runs.isEmpty, sourceLocation: sourceLocation)
        #expect(w.vms.firstChannels == nil, sourceLocation: sourceLocation)
    }

    @Test func aSizeAddsTheArgumentsAfterTheModel() async throws {
        let w = world()
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus", contextSize: "250000"))
        _ = try await w.startRunning()
        #expect(
            try RunAgentModelTests.argv(w) == [
                "claude", "--model", "opus", "--autocompact", "250000", "--version",
            ])
        #expect(
            contextStats(w) == .object(["size": .string("250000"), "compactAt": .int(250_000)]))
        w.agentExits()
    }

    @Test func autoAddsNothingAndTakesTheMarkOfTheModel() async throws {
        for (model, compactAt) in [
            ("opus[1m]", RecordJSON?.some(.int(400_000))), ("opus", .some(.int(200_000))),
            (nil, nil),
        ] as [(String?, RecordJSON?)] {
            for size in ["auto", nil] as [String?] {
                let w = world()
                w.config.set(FrozenRunConfig(configHash: "h", agentModel: model, contextSize: size))
                _ = try await w.startRunning()
                let expected = ["claude"] + (model.map { ["--model", $0] } ?? []) + ["--version"]
                #expect(try RunAgentModelTests.argv(w) == expected)
                var members: [String: RecordJSON] = ["size": .string("auto")]
                members["compactAt"] = compactAt
                #expect(contextStats(w) == .object(members))
                w.agentExits()
            }
        }
    }

    /// Security negative test: a stored size that is not a plain number in both ranges never
    /// reaches the records or the VM.
    @Test func aBadStoredSizeIsRefusedBeforeTheVM() async {
        let bad = [
            "200 000", " 200000", "+200000", "-200000", "200000.0", "0x30d40",
            String(repeating: "9", count: 30), "auto ", "--foo", "1;rm", "99999", "1000001",
            "200000\n", "", "AUTO",
        ]
        for size in bad {
            let w = world()
            w.config.set(FrozenRunConfig(configHash: "h", contextSize: size))
            await expectRefused(w, code: .configInvalid)
        }
    }

    /// A request that sets `size` for this run (the Run level), as the live resolver folds it.
    private func runLevel(_ w: World, _ size: String) -> StartRunRequest {
        w.config.set(FrozenRunConfig(configHash: "h", contextSize: size))
        var request = w.request()
        request.contextSize = size
        return request
    }

    /// Security negative test: from the Run level, a size inside the config's range but
    /// outside the definition's is refused.
    @Test func aRunLevelSizeOutsideTheAgentsRangeIsRefused() async {
        for size in ["100000", "149999", "900001", "1000000"] {
            let w = world()
            await expectRefused(w, code: .invalidState, request: runLevel(w, size))
        }
    }

    /// Security negative test: an agent with no `sizeArgs` and a start request that sets a size.
    @Test func anAgentWithoutSizeArgsRefusesARunLevelSize() async throws {
        for context in [nil, AgentDefinition.Context(compactCommand: "/compact")] {
            let w = world(context)
            await expectRefused(w, code: .invalidState, request: runLevel(w, "200000"))
        }
        // `auto` from the request is still fine.
        let w = world(nil)
        _ = try await w.coordinator.start(runLevel(w, "auto")) { _ in }
        #expect(try RunAgentModelTests.argv(w) == ["claude", "--version"])
        w.agentExits()
    }

    /// Review M1 (as amendment C33): a size from the Global or Project level that the agent
    /// cannot take does not stop the run. No argument is passed, the record says `auto`, and
    /// the run carries one plain note.
    @Test func aFileLevelSizeTheAgentCannotTakeIsNotedAndNotPassed() async throws {
        let cases: [(AgentDefinition.Context?, String, String)] = [
            (nil, "200000", "takes no context size setting, so run.context.size is not passed"),
            (
                .init(compactCommand: "/compact"), "300000",
                "takes no context size setting, so run.context.size is not passed"
            ),
            (Self.context, "100000", "takes a context size from 150000 to 900000 tokens"),
            (Self.context, "1000000", "so run.context.size 1000000 is not passed"),
        ]
        for (context, size, note) in cases {
            let w = world(context)
            w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus", contextSize: size))
            let started = try await w.startRunning()
            #expect(try RunAgentModelTests.argv(w) == ["claude", "--model", "opus", "--version"])
            #expect(started.warnings.filter { $0.contains("run.context.size") }.count == 1)
            #expect(started.warnings.contains { $0.contains(note) }, "\(started.warnings)")
            #expect(w.daemonLogLines.contains { $0.contains(note) })
            var members: [String: RecordJSON] = ["size": .string("auto")]
            if context?.windows.isEmpty == false { members["compactAt"] = .int(200_000) }
            #expect(contextStats(w) == .object(members))
            w.agentExits()
        }
    }

    /// Security negative test: a definition built without the parser that holds an unsafe
    /// entry is refused at launch too.
    @Test func anUnsafeSizeArgsEntryIsRefusedAtLaunch() async {
        for args in [
            ["--autocompact", "{size}", "$(x)"], ["`x`", "{size}"], ["a\nb", "{size}"],
            ["{file}", "{size}"], ["{size}", "{size}"], ["--settings=/x", "{size}"],
            ["--", "{size}"], ["-x", "{size}"],
        ] {
            let w = world(.init(sizeArgs: args, sizeRange: 100_000...1_000_000))
            w.config.set(FrozenRunConfig(configHash: "h", contextSize: "200000"))
            await expectRefused(w, code: .internal)
        }
    }

    /// Security negative test: the request's own size is checked with the config's code before
    /// anything else, and its text is not echoed.
    @Test func aBadRequestSizeIsRefusedEarly() async {
        for size in ["1;rm", "--foo", "auto ", "99999", "0x30d40"] {
            let w = world()
            var request = w.request()
            request.contextSize = size
            do {
                _ = try await w.coordinator.start(request) { _ in }
                Issue.record("started with \(size)")
            } catch let error as AviaryError {
                #expect(error.code == .configInvalid)
                // "auto " is a word of the message itself.
                if size != "auto " { #expect(!error.message.contains(size)) }
            } catch {
                Issue.record("unexpected \(error)")
            }
            #expect(w.config.calls == 0)
            #expect(w.records.runs.isEmpty)
        }
    }
}
