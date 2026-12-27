import Foundation
import Testing

@testable import AviaryKit

@Suite("ModelCodingTests")
struct ModelCodingTests {
    private let gen = ULIDGenerator(
        clock: { 1_700_000_000_000 }, random: { n in [UInt8](repeating: 1, count: n) })
    private let date: EpochMicroseconds = 1_700_000_000_123_456

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        let back = try JSONDecoder().decode(T.self, from: data)
        #expect(back == value)
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private var attrs: RecordJSON {
        .object([
            "n": .int(3), "f": .double(1.5), "ok": .bool(true), "s": .string("x"),
            "a": .array([.null, .int(1)]),
        ])
    }

    @Test func run() throws {
        try roundTrip(
            Run(
                id: RunID(generator: gen), projectId: "p1", agentId: "claude-code",
                agentVersion: "1.0", vmId: "vm-018", state: .running, exitCode: 0,
                startedAt: date, endedAt: date, cwd: "/work", argv: ["claude"],
                imageId: .golden(ImageID(generator: gen)), imageVersion: 2,
                imageDigest: "sha256:ab",
                profile: "strict", filesystemMode: .isolated, guestUser: .agent, guestUid: 1000,
                guestPrivileged: false, networkMode: .allowlist, changeApply: .manual,
                changeStatus: .pending, snapshotTaken: true, effectiveConfig: attrs,
                configOrigins: attrs, configHash: "h", coverage: attrs, gapCount: 1,
                chainHead: "c", stats: attrs))
    }

    @Test func event() throws {
        try roundTrip(
            Event(
                runId: RunID(generator: gen), id: 1, ts: 1_700_000_000_000_000, endTs: 2,
                kind: .net, source: .hostGateway, trust: .host, parentId: 0, toolUseId: "t",
                summary: "s", status: .ok, attrs: attrs, blobs: attrs, prevHash: "a", hash: "b"))
    }

    @Test func vm() throws {
        try roundTrip(
            VM(
                id: "vm-018", kind: .run, imageId: .base(BaseImageID(generator: gen)),
                guest: .linux,
                profile: attrs, state: .running, runId: RunID(generator: gen), buildId: "b",
                createdAt: date, startedAt: date, stoppedAt: date, deleteAfter: date))
    }

    @Test func image() throws {
        try roundTrip(
            Image(
                id: "img_x", kind: .project, baseDefinition: "b", projectId: "p",
                agentId: "a", guest: .macos, version: 1, imageKey: "k", digest: "d",
                baseImageId: "base_x", configSchema: 1, configHash: "h", state: .superseded,
                current: false, path: "/i", sizeBytes: 5, builtAt: date, buildId: "bb",
                manifest: attrs))
    }

    @Test func imageBuild() throws {
        try roundTrip(
            ImageBuild(
                id: "b", kind: .base, projectId: "p", agentId: "a", baseDefinition: "d",
                trigger: .guestUpdate, state: .cancelled, imageKey: "k", startedAt: date,
                endedAt: date, failedStep: "s", logBlob: "l", imageId: "i"))
    }

    @Test func project() throws {
        try roundTrip(
            Project(
                id: "p", path: "/p", name: "n", volumeId: "v", fileId: "f", configHash: "h",
                configValid: true, createdAt: date, lastRunAt: date))
    }

    @Test func imageIdsAcceptBothPrefixes() throws {
        let base = "base_" + ULID(value: 7).string
        let golden = "img_" + ULID(value: 7).string
        for raw in [base, golden] {
            #expect(AnyImageID(rawValue: raw)?.rawValue == raw)
            let run = Run(
                id: RunID(generator: gen), projectId: "p", agentId: "a", state: .queued,
                cwd: "/w", imageId: AnyImageID(rawValue: raw), profile: "strict",
                filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist)
            try roundTrip(run)
            #expect(try json(run).contains("\"imageId\":\"\(raw)\""))
            try roundTrip(
                VM(
                    id: "vm-1", kind: .build, imageId: AnyImageID(rawValue: raw), guest: .linux,
                    state: .booting, createdAt: date))
        }
        #expect(AnyImageID(rawValue: "vm_" + ULID(value: 7).string) == nil)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AnyImageID.self, from: Data("\"x_1\"".utf8))
        }
    }

    @Test func timestampsAreWholeMicroseconds() throws {
        let when = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(when.epochMicroseconds == 1_700_000_000_123_456)
        #expect(Date(epochMicroseconds: 1_700_000_000_123_456) == when)
        let json = try json(
            Project(id: "p", path: "/p", name: "n", configValid: true, createdAt: date))
        #expect(json.contains("\"createdAt\":1700000000123456"))
    }

    @Test func summaryIsCountedInUnicodeScalars() {
        let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let long = String(repeating: family, count: 41)
        let cut = Event.truncatedSummary(long)
        #expect(cut.unicodeScalars.count == 200)
        #expect(Event.truncatedSummary("short") == "short")
    }

    @Test func rule() throws {
        let rule = Rule(
            id: "anthropic-messages", name: "Claude API", host: "api.anthropic.com", port: 443,
            methods: ["POST"], paths: ["/v1/messages"], credential: "anthropic",
            maxRequestBytes: 33_554_432, websocket: false, schema: "anthropic-messages")
        try roundTrip(rule)
        try roundTrip(Rule(id: "ssh", protocol: .tcp, host: "github.com", port: 22))
        #expect(try json(rule).contains("\"maxRequestBytes\":33554432"))
    }

    @Test func credential() throws {
        try roundTrip(
            Credential(
                id: "anthropic", label: "L", header: "x-api-key", format: "Bearer {secret}",
                hosts: ["api.anthropic.com"], createdAt: date, lastUsedAt: date))
    }

    @Test func changeSetChangeApply() throws {
        let run = RunID(generator: gen)
        try roundTrip(
            ChangeSet(
                id: "cs", runId: run, checkpointN: 1, state: .partial, incomplete: true,
                stats: ChangeSetStats(added: 2, addedLines: 5, flagged: 1), createdAt: date,
                decidedAt: date))
        try roundTrip(
            Change(
                changesetId: "cs", path: "a/b", kind: .renamed, flags: [.large, .protected],
                oldPath: "a/c", reason: "r", baseHash: "x", agentHash: "y", mode: 0o755,
                decision: .held))
        try roundTrip(
            Apply(
                id: "ap", runId: run, changesetId: "cs", mode: .auto, ts: date,
                files: [
                    ApplyFileEntry(
                        path: "a/b", preHash: "x", postHash: "y", preMode: 0o644, postMode: 0o755)
                ],
                undoneAt: date))
    }

    @Test func connectionAndExchange() throws {
        let run = RunID(generator: gen)
        try roundTrip(
            Connection(
                runId: run, id: 1, startTs: 1, endTs: 2, protocol: "https",
                visibility: .metadataOnly, name: "n", address: "1.2.3.4", port: 443,
                sni: "s", alpn: "h2", bytesUp: 1, bytesDown: 2, packetsUp: 3,
                packetsDown: 4, status: .timedOut, ruleId: "r", reason: "x", pid: 7,
                pidTrust: .guestRoot))
        try roundTrip(
            Exchange(
                runId: run, id: 1, connectionId: 1, ts: 5, method: "POST", host: "h",
                path: "/p", status: 200, bytesUp: 1, bytesDown: 2, durationMs: 3,
                ruleId: "r", blocked: true, reason: "x", requestBlob: "a", responseBlob: "b",
                timings: attrs, tls: attrs))
    }

    @Test func guestUser() throws {
        #expect(try json(GuestUser.agent) == "\"agent\"")
        #expect(try json(GuestUser("builder")) == "\"builder\"")
        try roundTrip([GuestUser.root, GuestUser("builder")])
        #expect(GuestUser.agent.isAgent && GuestUser.root.isRoot)
    }

    @Test func rawValuesMatchTheSpec() {
        #expect(GuestOS.allCases.map(\.rawValue) == ["linux", "macos"])
        #expect(Trust.allCases.map(\.rawValue) == ["host", "guest", "guest-root", "agent"])
        #expect(
            EventKind.allCases.map(\.rawValue) == [
                "system", "user", "context", "assistant", "tool", "process", "file", "net", "dns",
                "blocked", "checkpoint", "apply", "gap", "alert", "lifecycle", "advisor",
                "browser", "loss",
            ])
        #expect(
            EventSource.allCases.map(\.rawValue) == [
                "host.gateway", "host.share", "host.vm", "host.monitor", "guest.sensor",
                "guest.terminal", "agent.hook", "agent.otel",
            ])
        #expect(EventStatus.allCases.map(\.rawValue) == ["ok", "error", "blocked", "running"])
        #expect(
            RunState.allCases.map(\.rawValue) == [
                "queued", "starting", "running", "paused", "completed", "failed", "interrupted",
            ])
        #expect(
            RunChangeStatus.allCases.map(\.rawValue) == [
                "none", "pending", "partial", "applied", "discarded", "direct", "carried",
            ])
        #expect(FilesystemMode.allCases.map(\.rawValue) == ["isolated", "direct"])
        #expect(
            NetworkMode.allCases.map(\.rawValue) == ["allowlist", "open", "blocked", "agent-mcp"])
        #expect(ChangeApplyMode.allCases.map(\.rawValue) == ["manual", "automatic"])
        #expect(VMKind.allCases.map(\.rawValue) == ["run", "warm", "build"])
        #expect(ImageKind.allCases.map(\.rawValue) == ["base", "project"])
        #expect(ImageState.allCases.map(\.rawValue) == ["ready", "superseded", "deleting"])
        #expect(
            BuildTrigger.allCases.map(\.rawValue) == [
                "config", "base", "age", "manual", "guest-update",
            ])
        #expect(
            BuildState.allCases.map(\.rawValue) == [
                "queued", "running", "succeeded", "failed", "cancelled", "interrupted",
            ])
        #expect(
            ChangeSetState.allCases.map(\.rawValue) == [
                "pending", "partial", "applied", "discarded",
            ])
        #expect(
            ChangeDecision.allCases.map(\.rawValue) == [
                "pending", "held", "applied", "skipped", "discarded",
            ])
        #expect(
            CheckpointTrigger.allCases.map(\.rawValue) == ["run-end", "stop", "turn", "manual"])
        #expect(ApplyMode.allCases.map(\.rawValue) == ["auto", "manual"])
    }
}
