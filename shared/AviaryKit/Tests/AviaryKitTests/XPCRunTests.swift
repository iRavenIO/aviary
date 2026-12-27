import Foundation
import Security
import XCTest

@testable import AviaryKit

/// An exported object for the tests. Replies are canned; `hang` never replies.
final class FakeDaemon: NSObject, AviaryDaemonProtocol, @unchecked Sendable {
    static let goldenUnused = try? XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    var protocolVersion = ProtocolVersion.current
    var hang = false
    var terminalPair: (client: FileHandle, daemon: FileHandle)?
    let helloCalls = LockedBox(0)
    let lastRequest = LockedBox<StartRunRequest?>(nil)
    let shellPeer = LockedBox<FileHandle?>(nil)
    let shellSize = LockedBox<[Int]>([])

    static let summary = RunSummary(
        id: "run-1", projectId: "p-abc123", agentId: "claude-code", state: .running,
        cwd: "/tmp/p", profile: "standard")

    func hello(clientVersion: Int, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        helloCalls.set(helloCalls.get() + 1)
        let r = XPCEnvelope.reply(
            Result<DaemonInfo, AviaryError>.success(
                DaemonInfo(protocolVersion: protocolVersion, daemonVersion: "t")))
        reply(r.payload, r.error)
    }

    func startRun(
        request: Data, progress: RunProgressSink,
        reply: @escaping @Sendable (Data?, FileHandle?, Data?) -> Void
    ) {
        if hang { return }
        guard let decoded = try? XPCEnvelope.decode(StartRunRequest.self, from: request) else {
            let r = XPCEnvelope.reply(
                Result<StartRunReply, AviaryError>.failure(AviaryError(.internal, message: "bad")))
            reply(nil, nil, r.error)
            return
        }
        lastRequest.set(decoded)
        if let line = try? XPCEnvelope.encode(RunProgress(runId: "run-1", text: "building")) {
            progress.runProgress(line)
        }
        let pair = terminalPair
        let r = XPCEnvelope.reply(
            Result<StartRunReply, AviaryError>.success(
                StartRunReply(runId: "run-1", banner: "banner", warnings: ["w"])))
        reply(r.payload, pair?.client, r.error)
    }

    /// Answers with `<name>=<the file's bytes>` for each file, so a test sees that every handle
    /// crossed in order.
    func importFiles(
        request: Data, files: [FileHandle], reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try? XPCEnvelope.decode(ImportFilesRequest.self, from: request)
        var paths: [String] = []
        for (name, file) in zip(decoded?.names ?? [], files) {
            let bytes = (try? file.readToEnd()) ?? Data()
            paths.append(name + "=" + String(decoding: bytes, as: UTF8.self))
            try? file.close()
        }
        let r = XPCEnvelope.reply(
            Result<ImportFilesReply, AviaryError>.success(
                ImportFilesReply(runId: decoded?.runId ?? "", paths: paths)))
        reply(r.payload, r.error)
    }

    func openShell(
        runId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        guard runId == "run-1" else {
            let r = XPCEnvelope.reply(
                Result<RunSummary, AviaryError>.failure(
                    AviaryError(.invalidState, message: "not running")))
            reply(nil, r.error)
            return
        }
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            reply(nil, nil)
            return
        }
        shellPeer.set(FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
        shellSize.set([rows, columns])
        reply(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func sshKeyPath(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(
            try! XPCEnvelope.encode(SSHKeyPathReply(path: "/tmp/aviary-test/ssh/id_ed25519")), nil)
    }

    func desktopRoots(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func setDesktopRoots(roots: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func removeDesktopWritable(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func openDesktopSSH(reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        openSSH(runId: "run-1", reply: reply)
    }

    func openSSH(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        guard runId == "run-1" else {
            let r = XPCEnvelope.reply(
                Result<RunSummary, AviaryError>.failure(
                    AviaryError(.invalidState, message: "no SSH gate")))
            reply(nil, r.error)
            return
        }
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            reply(nil, nil)
            return
        }
        shellPeer.set(FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
        reply(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func attachRun(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        if hang { return }
        guard runId == "run-1" else {
            let r = XPCEnvelope.reply(
                Result<RunSummary, AviaryError>.failure(
                    AviaryError(.invalidState, message: "not running")))
            reply(nil, r.error)
            return
        }
        guard let pair = terminalPair else {
            reply(nil, nil)
            return
        }
        reply(pair.client, nil)
    }

    func pauseRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        if hang { return }
        var paused = Self.summary
        paused.standby = true
        let result: Result<RunSummary, AviaryError> =
            runId == "run-1"
            ? .success(paused)
            : .failure(AviaryError(.invalidState, message: "Run \(runId) is not Running."))
        let r = XPCEnvelope.reply(result)
        reply(r.payload, r.error)
    }

    func stopRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        if hang { return }
        let result: Result<RunSummary, AviaryError> =
            runId == "run-1"
            ? .success(Self.summary) : .failure(AviaryError(.notFound, message: "no run"))
        let r = XPCEnvelope.reply(result)
        reply(r.payload, r.error)
    }

    func runResult(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let r = XPCEnvelope.reply(
            Result<RunResultReply, AviaryError>.success(
                RunResultReply(
                    runId: runId, state: .completed,
                    result: RunResult(exitStatus: 0, endReason: .exited, lastMessage: "done"))))
        reply(r.payload, r.error)
    }

    func setKeepRunning(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let r = XPCEnvelope.reply(Result<RunSummary, AviaryError>.success(Self.summary))
        reply(r.payload, r.error)
    }

    func setRunLabel(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        var run = Self.summary
        if let label = try? XPCEnvelope.decode(SetRunLabelRequest.self, from: request) {
            run.title = label.title
            run.pinned = label.pinned
        }
        let r = XPCEnvelope.reply(Result<RunSummary, AviaryError>.success(run))
        reply(r.payload, r.error)
    }

    func listRuns(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let r = XPCEnvelope.reply(Result<[RunSummary], AviaryError>.success([Self.summary]))
        reply(r.payload, r.error)
    }

    /// The `autoRebuild` of the fake's image list.
    var autoRebuild = true

    func listImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let r = XPCEnvelope.reply(
            Result<ImageListReply, AviaryError>.success(
                ImageListReply(
                    images: [
                        ImageSummary(
                            kind: .base, agentId: "claude-code", version: 2, status: .ready)
                    ], autoRebuild: autoRebuild)))
        reply(r.payload, r.error)
    }

    func runSettings(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(RunSettingsRequest.self, from: request)
        let result: Result<RunSettingsReply, AviaryError> =
            decoded.map {
                .success(
                    RunSettingsReply(
                        runId: $0.runId,
                        rows: [
                            RunSettingRow(
                                key: RunSettingKey.vmCpus.rawValue, value: "4", level: .project,
                                savable: true, projectValue: "6")
                        ]))
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func accessRequests(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(AccessRequestsRequest.self, from: request)
        let result: Result<[AccessRequest], AviaryError> =
            decoded.map {
                .success([
                    AccessRequest(
                        id: "r1", runId: $0.runId ?? "run-1", kind: .host, target: "example.com",
                        port: 443, reason: "to fetch docs", source: .agent, raisedAt: 5)
                ])
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func answerAccessRequest(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(AnswerAccessRequestRequest.self, from: request)
        let result: Result<AccessRequest, AviaryError> =
            decoded.map {
                .success(
                    AccessRequest(
                        id: $0.id, runId: $0.runId, kind: .host, target: "example.com",
                        source: .gateway, raisedAt: 5))
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    // Each container call echoes its request.
    func containers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ContainersRequest.self, from: request)
        let result: Result<ContainersReply, AviaryError> =
            decoded.map {
                .success(
                    ContainersReply(
                        runId: $0.runId, supported: true,
                        containers: [
                            ContainerRow(
                                id: "abcdef012345", name: "db", image: "postgres:16",
                                ports: "5432/tcp", project: "app", state: .running, exitCode: -1,
                                startedAt: 7)
                        ], listedAt: 9))
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func containerLog(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ContainerLogRequest.self, from: request)
        let result: Result<ContainerLogReply, AviaryError> =
            decoded.map {
                .success(
                    ContainerLogReply(
                        runId: $0.runId, id: $0.id, supported: true, data: Data("hi\n".utf8),
                        next: $0.after + 1, missed: false))
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func containerAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(ContainerActionRequest.self, from: request)
        let result: Result<ContainerActionReply, AviaryError> =
            decoded.map {
                .success(ContainerActionReply(runId: $0.runId, id: $0.id, action: $0.action))
            }
            ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func containerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ContainerImagesReply, AviaryError>.success(
                ContainerImagesReply(
                    images: [
                        ContainerImage(
                            repository: "library/python", tag: "3.12", digest: "sha256:aa",
                            sizeBytes: 10, lastUsed: 3)
                    ], totalBytes: 10)))
        reply(made.payload, made.error)
    }

    func removeContainerImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(RemoveContainerImageRequest.self, from: request)
        let result: Result<ContainerImagesReply, AviaryError> =
            decoded.map { _ in .success(ContainerImagesReply(images: [], totalBytes: 0)) }
            ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func resumeLog(reply: @escaping @Sendable (Data?, Data?) -> Void) { reply(nil, nil) }

    func clearContainerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ContainerImagesReply, AviaryError>.success(
                ContainerImagesReply(images: [], totalBytes: 0)))
        reply(made.payload, made.error)
    }

    func takeMacVersion(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(TakeMacVersionRequest.self, from: request)
        let result: Result<TakeMacVersionReply, AviaryError> =
            decoded.map { .success(TakeMacVersionReply(runId: $0.runId, path: $0.path)) }
            ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func setProjectSetting(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(SetProjectSettingRequest.self, from: request)
        let result: Result<SetProjectSettingReply, AviaryError> =
            decoded.map {
                RunSettingKey(rawValue: $0.key)?.isSavable == true
                    ? .success(
                        SetProjectSettingReply(
                            runId: $0.runId, key: $0.key, value: $0.value, values: $0.values))
                    : .failure(
                        AviaryError(
                            .invalidState, message: "This setting cannot be saved for the project.")
                    )
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func getRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        stopRun(runId: runId, reply: reply)
    }

    func effectiveConfig(
        projectId: String, agentId: String, overrides: Data,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, nil) }
    func readConfigFile(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, nil)
    }
    func validateConfig(
        path: String, text: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        reply(nil, nil)
    }
    func saveConfigFile(
        path: String, text: String, baseHash: String,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, nil) }

    /// Events: answers with one event whose id is `afterId + 1`; run `unknown` is `notFound`.
    func events(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(EventsRequest.self, from: request)
        let result: Result<EventsPage, AviaryError>
        if let decoded, decoded.runId != "unknown", decoded.violation == nil,
            let runId = RunID(rawValue: decoded.runId)
        {
            let event = Event(
                runId: runId, id: decoded.afterId + 1, ts: 5, kind: .net, source: .hostGateway,
                trust: .host, summary: "GET example.com/", status: .ok)
            result = .success(
                EventsPage(
                    events: [event], lastId: event.id, hasMore: false, state: .running))
        } else {
            result = .failure(AviaryError(.notFound, message: "No such run."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    /// `runPolicy` answers a live policy for any run but `unknown`; `removeRule` echoes the ids.
    func runPolicy(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(RunPolicyRequest.self, from: request)
        let result: Result<RunPolicyReply, AviaryError>
        if let decoded, decoded.runId != "unknown" {
            result = .success(
                RunPolicyReply(
                    live: true, profile: "default", networkMode: .allowlist,
                    rules: [RunPolicyRule(id: "r1", host: "a.example", removable: true)],
                    credentialSlots: ["anthropic"], filesystemMode: .isolated,
                    changeApplyMode: .manual, agentPermissionMode: .ask))
        } else {
            result = .failure(AviaryError(.notFound, message: "No such run."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func setNetworkMode(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(SetNetworkModeRequest.self, from: request)
        let result: Result<SetNetworkModeReply, AviaryError> =
            decoded.map { .success(SetNetworkModeReply(runId: $0.runId, mode: $0.mode)) }
            ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func setAgentPermissions(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(SetAgentPermissionsRequest.self, from: request)
        let result: Result<SetAgentPermissionsReply, AviaryError> =
            decoded.map {
                .success(
                    SetAgentPermissionsReply(runId: $0.runId, mode: $0.mode, fixedByOpenMode: true))
            } ?? .failure(AviaryError(.invalidState, message: "bad request"))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func removeRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(RemoveRuleRequest.self, from: request)
        let result: Result<RemoveRuleReply, AviaryError>
        if let decoded, decoded.runId != "unknown" {
            result = .success(RemoveRuleReply(runId: decoded.runId, ruleId: decoded.ruleId))
        } else {
            result = .failure(AviaryError(.notFound, message: "No such run."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    /// Answers `data` of 3 bytes and `cut` for event 2; run `unknown` or a bad request is refused.
    func eventBlob(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(EventBlobRequest.self, from: request)
        let result: Result<EventBlobReply, AviaryError>
        if let decoded, decoded.runId != "unknown", decoded.violation == nil {
            result = .success(EventBlobReply(data: Data([1, 2, 3]), cut: decoded.eventId == 2))
        } else {
            result = .failure(AviaryError(.notFound, message: "No such run."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    /// Answers one item and a cursor for a sound request; a request that breaks a rule is
    /// refused with its violation.
    func allEvents(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(AllEventsRequest.self, from: request)
        let result: Result<AllEventsPage, AviaryError>
        if let decoded, decoded.violation == nil {
            let event = Event(
                runId: RunID(ulid: ULID(value: 7)), id: 1, ts: 5, kind: .net,
                source: .hostGateway, trust: .host, summary: "GET a", status: .ok)
            result = .success(
                AllEventsPage(
                    items: [AllEventsItem(event: event, agentId: "a", projectId: "p")],
                    nextCursor: "next",
                    totals: decoded.totals ? [AgentTotals(agentId: "a", runs: 1, requests: 1)] : nil
                ))
        } else {
            result = .failure(
                decoded?.violation ?? AviaryError(.invalidState, message: "Bad request."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    /// Answers one host row and a cursor for a sound request; a request that breaks a rule is
    /// refused with its violation.
    func networkHosts(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try? XPCEnvelope.decode(NetworkHostsRequest.self, from: request)
        let result: Result<NetworkHostsPage, AviaryError>
        if let decoded, decoded.violation == nil {
            let row = NetworkHostSummary(
                host: "api.example.com", runs: 1, requests: 2, blocked: 0, bytesUp: 3,
                bytesDown: 4, firstTs: 5, lastTs: 6,
                buckets: Array(repeating: 0, count: NetworkHostSummary.bucketCount),
                addresses: ["93.184.216.34"])
            result = .success(
                NetworkHostsPage(
                    rows: [row], nextCursor: "next", windowStart: 5, windowEnd: 6,
                    unplacedBlocked: decoded.cursor == nil ? 0 : nil))
        } else {
            result = .failure(
                decoded?.violation ?? AviaryError(.invalidState, message: "Bad request."))
        }
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }

    func signInWays(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<SignInWaysReply, AviaryError>.success(SignInWaysReply(ways: [])))
        reply(made.payload, made.error)
    }

    func contextFiles(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ContextFilesReply, AviaryError>.success(
                ContextFilesReply(entries: [XPCContextFilesTests.listing])))
        reply(made.payload, made.error)
    }

    func readContextFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<ContextFileReply, AviaryError>.success(XPCContextFilesTests.file))
        reply(made.payload, made.error)
    }

    // Golden images (protocol 26): not used by these tests.

    func listCustomImages(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func startImageSession(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func imageSessionStatus(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func openImageSessionShell(
        sessionId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        reply(nil, Self.goldenUnused)
    }

    func createCustomImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func cancelImageSession(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func renameCustomImageTag(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func deleteCustomImage(imageId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func setCustomImageChoice(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func mcpServers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func setMcpServerWay(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func memoryOverview(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func readMemoryFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func memoryLinks(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func setMemoryLink(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func memoryProposals(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func decideMemoryProposal(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.goldenUnused)
    }

    func networkCoverage(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let result: Result<NetworkCoverage, AviaryError> =
            runId == "unknown"
            ? .failure(AviaryError(.notFound, message: "No such run."))
            : .success(
                NetworkCoverage(
                    connections: 4, inspected: 2, metadataOnly: 1, blocked: 1,
                    droppedIPv6Packets: 3))
        let made = XPCEnvelope.reply(result)
        reply(made.payload, made.error)
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ new: T) { lock.withLock { value = new } }
    func get() -> T { lock.withLock { value } }
}

final class XPCRunTests: XCTestCase {
    private func make(
        _ daemon: FakeDaemon, policy: PeerPolicy = .debug()
    ) throws -> (DaemonListener, DaemonConnection) {
        let listener = try DaemonListener(target: .anonymous, policy: policy) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        return (listener, connection)
    }

    func testAccessRequestCallsRoundTrip() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let all = try await connection.accessRequests()
        XCTAssertEqual(all.map(\.runId), ["run-1"])
        let one = try await connection.accessRequests(AccessRequestsRequest(runId: "run-9"))
        XCTAssertEqual(one.first?.runId, "run-9")
        XCTAssertEqual(one.first?.reason, "to fetch docs")
        let answered = try await connection.answerAccessRequest(
            AnswerAccessRequestRequest(runId: "run-9", id: "r1", answer: .session))
        XCTAssertEqual(answered.id, "r1")
        XCTAssertEqual(answered.runId, "run-9")
    }

    func testTakeMacVersionRoundTrips() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let done = try await connection.takeMacVersion(
            TakeMacVersionRequest(runId: "run-9", path: "/Users/me/project/a.txt"))
        XCTAssertEqual(done.runId, "run-9")
        XCTAssertEqual(done.path, "/Users/me/project/a.txt")
    }

    func testContainerCallsRoundTrip() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let list = try await connection.containers(ContainersRequest(runId: "run-9"))
        XCTAssertEqual(list.runId, "run-9")
        XCTAssertEqual(list.containers.map(\.state), [.running])
        XCTAssertEqual(list.listedAt, 9)
        let log = try await connection.containerLog(
            ContainerLogRequest(runId: "run-9", id: "abcdef012345", after: 4))
        XCTAssertEqual(log.data, Data("hi\n".utf8))
        XCTAssertEqual(log.next, 5)
        let done = try await connection.containerAction(
            ContainerActionRequest(runId: "run-9", id: "abcdef012345", action: .restart))
        XCTAssertEqual(done.action, .restart)
        let images = try await connection.containerImages()
        XCTAssertEqual(images.images.map(\.tag), ["3.12"])
        let removed = try await connection.removeContainerImage(
            RemoveContainerImageRequest(repository: "library/python", tag: "3.12"))
        XCTAssertEqual(removed.images, [])
        let cleared = try await connection.clearContainerImages()
        XCTAssertEqual(cleared.totalBytes, 0)
    }

    func testRoundTripOfEveryMethod() async throws {
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }

        let info = try await connection.hello()
        XCTAssertEqual(info.protocolVersion, ProtocolVersion.current)

        let lines = LockedBox<[String]>([])
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/tmp/p", workingFolder: "/tmp/p/sub",
            columns: 100, rows: 30, environment: ["A": "1"], arguments: ["--version"],
            stdin: .pipe, profile: "strict", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, allow: ["example.com"], changeApply: .manual,
            vmProfile: "small", cpus: 2, memory: "4GiB", imageVersion: 3, waitForImage: true)
        let started = try await connection.startRun(request) { p in
            lines.set(lines.get() + [p.text])
        }
        XCTAssertEqual(
            started.reply, StartRunReply(runId: "run-1", banner: "banner", warnings: ["w"]))
        XCTAssertNil(started.terminal)
        XCTAssertEqual(daemon.lastRequest.get(), request)
        // The progress line is a message on the same connection; allow it a moment.
        for _ in 0..<50 where lines.get().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(lines.get(), ["building"])

        let stopped = try await connection.stopRun("run-1")
        XCTAssertEqual(stopped, FakeDaemon.summary)
        let paused = try await connection.pauseRun("run-1")
        XCTAssertEqual(paused.standby, true)
        do {
            _ = try await connection.pauseRun("run-2")
            XCTFail("a run that is not Running was paused")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
        let list = try await connection.listRuns(RunListRequest(states: [.running]))
        XCTAssertEqual(list, [FakeDaemon.summary])
        let one = try await connection.getRun("run-1")
        XCTAssertEqual(one, FakeDaemon.summary)
        let ended = try await connection.runResult("run-1")
        XCTAssertEqual(ended.result.lastMessage, "done")
        let images = try await connection.listImages()
        XCTAssertEqual(
            images,
            [ImageSummary(kind: .base, agentId: "claude-code", version: 2, status: .ready)])

        do {
            _ = try await connection.getRun("missing")
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
    }

    func testFileHandleCarriesBytesBothWays() async throws {
        let daemon = FakeDaemon()
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientEnd = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let daemonEnd = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        daemon.terminalPair = (clientEnd, daemonEnd)
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }

        let started = try await connection.startRun(
            StartRunRequest(agentId: "claude-code", projectRoot: "/p", workingFolder: "/p"))
        let terminal = try XCTUnwrap(started.terminal)
        try terminal.write(contentsOf: Data("to-daemon".utf8))
        let got = try daemonEnd.read(upToCount: 9)
        XCTAssertEqual(got, Data("to-daemon".utf8))
        try daemonEnd.write(contentsOf: Data("to-client".utf8))
        XCTAssertEqual(try terminal.read(upToCount: 9), Data("to-client".utf8))
    }

    func testAttachRunCarriesTheTerminalAndItsRefusal() async throws {
        let daemon = FakeDaemon()
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientEnd = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let daemonEnd = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        daemon.terminalPair = (clientEnd, daemonEnd)
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }

        let terminal = try await connection.attachRun("run-1")
        try terminal.write(contentsOf: Data("second".utf8))
        XCTAssertEqual(try daemonEnd.read(upToCount: 6), Data("second".utf8))

        do {
            _ = try await connection.attachRun("run-2")
            XCTFail("expected invalidState")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
    }

    /// openShell carries a socket and its refusal; a size outside 1 to
    /// 1000 is refused before anything is sent.
    func testOpenShellCarriesTheSocketAndRefusesABadSizeLocally() async throws {
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        let shell = try await connection.openShell("run-1", rows: 24, columns: 80)
        XCTAssertEqual(daemon.shellSize.get(), [24, 80])
        try shell.write(contentsOf: Data("ls".utf8))
        XCTAssertEqual(try daemon.shellPeer.get()?.read(upToCount: 2), Data("ls".utf8))
        do {
            _ = try await connection.openShell("run-2", rows: 24, columns: 80)
            XCTFail("expected invalidState")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
        for (rows, columns) in [(0, 80), (24, 0), (1001, 80), (24, 1001), (-1, -1)] {
            daemon.shellSize.set([])
            do {
                _ = try await connection.openShell("run-1", rows: rows, columns: columns)
                XCTFail("expected a refusal for \(rows)x\(columns)")
            } catch {
                XCTAssertEqual((error as? AviaryError)?.message, ShellLimits.sizeMessage)
            }
            XCTAssertEqual(daemon.shellSize.get(), [], "nothing was sent")
        }
    }

    /// openSSH carries a socket and its refusal.
    func testOpenSSHCarriesTheSocketAndItsRefusal() async throws {
        XCTAssertGreaterThanOrEqual(ProtocolVersion.current, 45)
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        let ssh = try await connection.openSSH("run-1")
        try ssh.write(contentsOf: Data("SSH-2.0".utf8))
        XCTAssertEqual(try daemon.shellPeer.get()?.read(upToCount: 7), Data("SSH-2.0".utf8))
        do {
            _ = try await connection.openSSH("run-2")
            XCTFail("expected invalidState")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
    }

    /// sshKeyPath carries the path of the key.
    func testSSHKeyPathCarriesThePath() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let path = try await connection.sshKeyPath()
        XCTAssertEqual(path, "/tmp/aviary-test/ssh/id_ed25519")
    }

    /// An array of file handles crosses XPC in order, each with its name.
    func testImportFilesCarriesEveryHandleInOrder() async throws {
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("xpc-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var handles: [FileHandle] = []
        for (index, text) in ["one", "two", "three"].enumerated() {
            let url = folder.appendingPathComponent("f\(index)")
            try Data(text.utf8).write(to: url)
            handles.append(try FileHandle(forReadingFrom: url))
        }
        let reply = try await connection.importFiles(
            ImportFilesRequest(runId: "run-1", names: ["a", "b", "c"]), files: handles)
        XCTAssertEqual(reply.runId, "run-1")
        XCTAssertEqual(reply.paths, ["a=one", "b=two", "c=three"])
    }

    func testAttachRunWithNeitherTerminalNorErrorIsInternal() async throws {
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.attachRun("run-1")
            XCTFail("expected internal")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .internal)
        }
    }

    func testProtocolMismatchGivesRestartError() async throws {
        let daemon = FakeDaemon()
        daemon.protocolVersion = ProtocolVersion.current + 1
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.hello()
            XCTFail("expected a mismatch")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.message, "Restart Aviary to finish updating")
        }
    }

    func testInvalidatedConnectionGivesInternalWithReason() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer { listener.invalidate() }
        connection.close()
        do {
            _ = try await connection.hello()
            XCTFail("expected an error")
        } catch {
            let e = try XCTUnwrap(error as? AviaryError)
            XCTAssertEqual(e.code, .internal)
            XCTAssertTrue(e.message.contains("closed"), e.message)
        }
    }

    func testCallInFlightThrowsWhenConnectionCloses() async throws {
        let daemon = FakeDaemon()
        daemon.hang = true
        let (listener, connection) = try make(daemon)
        defer { listener.invalidate() }
        async let result: Result<RunSummary, any Error> = {
            do { return .success(try await connection.stopRun("run-1")) } catch {
                return .failure(error)
            }
        }()
        try await Task.sleep(for: .milliseconds(200))
        connection.close()
        switch await result {
        case .success: XCTFail("expected an error")
        case .failure(let error): XCTAssertEqual((error as? AviaryError)?.code, .internal)
        }
    }

    func testListenerPolicyRefusesOtherUser() async throws {
        let other = geteuid() &+ 1
        let (listener, connection) = try make(FakeDaemon(), policy: .debug(uid: other))
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.hello()
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .internal)
        }
    }

    func testListenerRefusesEmptyRequirement() {
        XCTAssertThrowsError(
            try DaemonListener(target: .anonymous, policy: .signed(requirement: "")) {
                FakeDaemon()
            })
    }

    func testSetRunLabelRoundTripsAndTheTitleIsCleaned() async throws {
        let (listener, connection) = try make(FakeDaemon())
        defer {
            connection.close()
            listener.invalidate()
        }
        let run = try await connection.setRunLabel(
            SetRunLabelRequest(runId: "run-1", title: "T", pinned: true))
        XCTAssertEqual(run.title, "T")
        XCTAssertEqual(run.pinned, true)
        XCTAssertEqual(SetRunLabelRequest.cleanTitle(" a\u{0000}b\n "), "ab")
        XCTAssertNil(SetRunLabelRequest.cleanTitle(" \t "))
        XCTAssertEqual(
            SetRunLabelRequest.cleanTitle(String(repeating: "x", count: 250))?.count, 200)
    }
}

final class XPCDetachedRequestTests: XCTestCase {
    func testDetachedSurvivesTheEnvelopeAndDefaultsToNil() throws {
        var request = StartRunRequest(agentId: "a", projectRoot: "/p", workingFolder: "/p")
        XCTAssertNil(request.detached)
        request.detached = true
        let data = try XPCEnvelope.encode(request)
        XCTAssertEqual(try XPCEnvelope.decode(StartRunRequest.self, from: data).detached, true)
    }

    func testARequestFromAnOlderClientDecodesWithNoDetachedKey() throws {
        let request = StartRunRequest(agentId: "a", projectRoot: "/p", workingFolder: "/p")
        var object =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
            as! [String: Any]
        object.removeValue(forKey: "detached")
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(try JSONDecoder().decode(StartRunRequest.self, from: data).detached)
    }
}

final class XPCPolicyTests: XCTestCase {
    func testReleaseRequirementString() throws {
        XCTAssertEqual(
            try PeerPolicy.releaseRequirement(teamIdentifier: "ABCDE12345"),
            "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"")
        XCTAssertEqual(
            try PeerPolicy.release(teamIdentifier: "ABCDE12345"),
            .signed(
                requirement:
                    "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\""))
    }

    func testMalformedTeamIdentifiersAreRefused() {
        for bad in ["", "abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE1234\"", "ABCDE 2345"] {
            XCTAssertThrowsError(try PeerPolicy.releaseRequirement(teamIdentifier: bad), bad) {
                XCTAssertEqual(($0 as? AviaryError)?.code, .internal)
            }
            XCTAssertThrowsError(try PeerPolicy.release(teamIdentifier: bad), bad)
        }
    }

    func testDebugPolicyComparesUserIds() {
        let policy = PeerPolicy.debug(uid: 501)
        XCTAssertTrue(policy.accepts(peerUserId: 501))
        XCTAssertFalse(policy.accepts(peerUserId: 502))
        XCTAssertEqual(PeerPolicy.debug(), .sameUser(uid: geteuid()))
    }

    func testSignedPolicyComparesUserIdsToo() throws {
        let policy = try PeerPolicy.release(teamIdentifier: "ABCDE12345")
        XCTAssertTrue(policy.accepts(peerUserId: geteuid()))
        XCTAssertFalse(policy.accepts(peerUserId: geteuid() &+ 1))
    }

    func testAProgramWithATeamDemandsThatTeam() throws {
        XCTAssertEqual(
            try PeerPolicy.forThisProgram { () throws(AviaryError) -> String? in "ABCDE12345" },
            try PeerPolicy.release(teamIdentifier: "ABCDE12345"))
    }

    func testAProgramWithoutATeamChecksTheUserId() throws {
        XCTAssertEqual(
            try PeerPolicy.forThisProgram { () throws(AviaryError) -> String? in nil }, .debug())
    }

    func testAnUnreadableSignatureOrBadTeamGivesNoPolicy() {
        XCTAssertThrowsError(
            try PeerPolicy.forThisProgram { () throws(AviaryError) -> String? in
                throw AviaryError(.internal, message: "unreadable")
            })
        for bad in ["", "ABCDE1234\""] {
            XCTAssertThrowsError(
                try PeerPolicy.forThisProgram { () throws(AviaryError) -> String? in bad }, bad)
        }
    }

    func testNoTeamIsToldFromAFailedRead() throws {
        let key = kSecCodeInfoTeamIdentifier as String
        XCTAssertEqual(
            try ProgramSignature.team(status: errSecSuccess, information: [key: "ABCDE12345"]),
            "ABCDE12345")
        XCTAssertNil(try ProgramSignature.team(status: errSecSuccess, information: [:]))
        XCTAssertNil(try ProgramSignature.team(status: errSecCSUnsigned, information: nil))
        for status in [errSecCSStaticCodeNotFound, errSecCSSignatureFailed, errSecInternalError] {
            XCTAssertThrowsError(try ProgramSignature.team(status: status, information: [:]))
        }
        XCTAssertThrowsError(try ProgramSignature.team(status: errSecSuccess, information: nil))
        XCTAssertThrowsError(
            try ProgramSignature.team(status: errSecSuccess, information: [key: "short"]))
        XCTAssertThrowsError(
            try ProgramSignature.team(status: errSecSuccess, information: [key: 7]))
    }

    /// The real read works in the test process, whoever signed it.
    func testTheOwnSignatureCanBeRead() throws {
        let team = try ProgramSignature.teamIdentifier()
        XCTAssertTrue(team.map(PeerPolicy.isValid(teamIdentifier:)) ?? true)
    }

    /// Security negative test: same user, but not signed by the demanded team.
    func testAPeerOfAnotherTeamReachesNothing() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(
            target: .anonymous, policy: .release(teamIdentifier: "ABCDE12345")
        ) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.hello()
            XCTFail("a peer without the team was answered")
        } catch {}
        XCTAssertEqual(daemon.helloCalls.get(), 0)
    }

    func testServiceNames() {
        XCTAssertEqual(ServiceName.release, "com.iraven.aviary.daemon")
        // SHA-256("/tmp/aviary-root") starts with the 8 hex below.
        let name = ServiceName.debug(root: "/tmp/aviary-root")
        XCTAssertEqual(name, "com.iraven.aviary.daemon.dev.f9b3d95a")
        XCTAssertEqual(name.count, "com.iraven.aviary.daemon.dev.".count + 8)
        XCTAssertNotEqual(name, ServiceName.debug(root: "/tmp/other"))
        XCTAssertEqual(name, ServiceName.debug(root: "/tmp/aviary-root"))
    }

    func testRequestCodingKeepsOverrideNames() throws {
        let request = StartRunRequest(
            agentId: "a", projectRoot: "/p", workingFolder: "/p", cpus: 2, waitForImage: true)
        let json = String(decoding: try XPCEnvelope.encode(request), as: UTF8.self)
        for key in ["\"cpus\"", "\"waitForImage\""] { XCTAssertTrue(json.contains(key)) }
        XCTAssertFalse(json.contains("\"profile\""))
    }

    func testNewOptionalFieldsAreCodedAndOldEncodingsStillDecode() throws {
        let reply = StartRunReply(runId: "r", terminalFilter: false)
        let back = try XPCEnvelope.decode(
            StartRunReply.self, from: try XPCEnvelope.encode(reply))
        XCTAssertEqual(back.terminalFilter, false)
        let summary = RunSummary(
            id: "r", projectId: "p", agentId: "a", state: .completed, cwd: "/c", profile: "strict",
            outputFolder: "/data/runs/r/workspace")
        let summaryBack = try XPCEnvelope.decode(
            RunSummary.self, from: try XPCEnvelope.encode(summary))
        XCTAssertEqual(summaryBack.outputFolder, "/data/runs/r/workspace")
        // An older daemon sends neither field.
        let oldReply = Data(#"{"runId":"r","banner":"","warnings":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(StartRunReply.self, from: oldReply).terminalFilter)
        let oldSummary = Data(
            #"{"id":"r","projectId":"p","agentId":"a","state":"completed","cwd":"/c","profile":"x"}"#
                .utf8)
        XCTAssertNil(try JSONDecoder().decode(RunSummary.self, from: oldSummary).outputFolder)
    }

    /// Protocol 42: a resume that met a live run of its chain says so; an older reply decodes.
    func testTheLiveRunFieldIsCodedAndAnOlderReplyDecodes() throws {
        let reply = StartRunReply(runId: "r", liveRun: true)
        let json = String(decoding: try XPCEnvelope.encode(reply), as: UTF8.self)
        XCTAssertTrue(json.contains("\"liveRun\":true"))
        XCTAssertEqual(
            try XPCEnvelope.decode(StartRunReply.self, from: Data(json.utf8)).liveRun, true)
        let old = Data(#"{"runId":"r","banner":"","warnings":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(StartRunReply.self, from: old).liveRun)
    }

    func testRunSummaryWithTitleAndPinRoundTripsAndAnOlderOneDecodes() throws {
        var summary = RunSummary(
            id: "r", projectId: "p", agentId: "a", state: .completed, cwd: "/c", profile: "x")
        summary.title = "Fix login"
        summary.pinned = true
        let back = try XPCEnvelope.decode(RunSummary.self, from: try XPCEnvelope.encode(summary))
        XCTAssertEqual(back.title, "Fix login")
        XCTAssertEqual(back.pinned, true)
        let old = Data(
            #"{"id":"r","projectId":"p","agentId":"a","state":"completed","cwd":"/c","profile":"x"}"#
                .utf8)
        let decoded = try JSONDecoder().decode(RunSummary.self, from: old)
        XCTAssertNil(decoded.title)
        XCTAssertNil(decoded.pinned)
    }

    func testTheStoppingRefusalIsKnownByItsCodeAndText() {
        XCTAssertTrue(AviaryError.daemonStopping.isDaemonStopping)
        XCTAssertFalse(AviaryError(.invalidState, message: "Other.").isDaemonStopping)
        XCTAssertFalse(
            AviaryError(.internal, message: AviaryError.daemonStoppingMessage).isDaemonStopping)
    }
}

/// A request from an older client may still carry the retired `contextSize` field: it decodes and the field is dropped.
final class XPCContextSizeRequestTests: XCTestCase {
    func testARequestWithARetiredContextSizeKeyStillDecodes() throws {
        let request = StartRunRequest(agentId: "a", projectRoot: "/p", workingFolder: "/p")
        var object =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
            as! [String: Any]
        object["contextSize"] = "250000"
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(StartRunRequest.self, from: data)
        XCTAssertEqual(decoded.agentId, "a")
    }

    func testARowFromAnOlderDaemonDecodesWithNoLimits() throws {
        let json = #"""
            {"key": "run.vm.cpus", "level": "default", "savable": true}
            """#
        let row = try JSONDecoder().decode(RunSettingRow.self, from: Data(json.utf8))
        XCTAssertNil(row.limits)
        var limited = row
        limited.limits = RunSettingLimits(minimum: 1, maximum: 2, choices: ["auto"])
        let back = try JSONDecoder().decode(
            RunSettingRow.self, from: JSONEncoder().encode(limited))
        XCTAssertEqual(back.limits, limited.limits)
    }
}
