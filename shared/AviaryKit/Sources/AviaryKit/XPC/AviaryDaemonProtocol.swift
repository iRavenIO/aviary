import Foundation

/// The one XPC protocol of the daemon (spec 14.1). Arguments and replies are Codable structs
/// sent as JSON `Data`; see `XPCEnvelope`. Every reply has the form `(payload, error)`: exactly
/// one is non-nil, and `error` is a JSON `AviaryError`.
///
/// Declared in M0: the Session group and the Projects and configuration group. The other groups
/// of 14.1 are added when their milestone needs them (the milestones are those of
/// `docs/v1-amendments.md`):
///
/// - Runs (`previewRun`, `startRun`, `attachRun`, `stopRun`, `pauseRun`, `resumeRun`): M2
/// - Reading (`listRuns`, `getRun`, `events`, `subscribe`, `metrics`, `connections`, `exchanges`,
///   `logs`, `fileTree`, `fileDiff`): M2 to M5
/// - Changes (`changeSets`, `changeSet`, `apply`, `discard`, `undo`, `directChanges`): M3
/// - Projects, the rest (`listProjects`, `getProject`, `addProject`, `subscribeConfig`): M2
/// - Images and builds (`listImages`, `imageStatus`, `buildImage`, `buildBase`, `cancelBuild`,
///   `listBuilds`, `subscribeBuild`, `deleteImageVersion`): `listImages` in M6 part a, the
///   build methods in M2b (`readBuildLog` in place of `subscribeBuild`, amendment C7)
/// - VMs (`listVMs`, `stopVM`, `prepareWarmVM`): M1
/// - Credentials and agents (`credentials`, `testCredential`, `listAgents`, `getAgent`): M2
/// - Export (`exportRun`): M5
@objc(AviaryDaemonProtocol)
public protocol AviaryDaemonProtocol {
    // MARK: Session

    /// `hello(clientVersion) -> DaemonInfo`.
    func hello(
        clientVersion: Int,
        reply: @escaping @Sendable (_ info: Data?, _ error: Data?) -> Void
    )

    // MARK: Projects and configuration

    /// `effectiveConfig(projectId, agentId, overrides) -> EffectiveConfig`. Empty `projectId`
    /// and `agentId` mean none. `overrides` is JSON of the run-level overrides of 13.4.
    // Spec is silent: how "none" is spelled across XPC; an empty string is the plainest.
    func effectiveConfig(
        projectId: String,
        agentId: String,
        overrides: Data,
        reply: @escaping @Sendable (_ config: Data?, _ error: Data?) -> Void
    )

    /// `readConfigFile(path) -> (text, hash, diagnostics)`.
    func readConfigFile(
        path: String,
        reply: @escaping @Sendable (_ file: Data?, _ error: Data?) -> Void
    )

    /// `validateConfig(path, text) -> [Diagnostic]`.
    func validateConfig(
        path: String,
        text: String,
        reply: @escaping @Sendable (_ diagnostics: Data?, _ error: Data?) -> Void
    )

    /// `saveConfigFile(path, text, baseHash) -> SaveResult`.
    func saveConfigFile(
        path: String,
        text: String,
        baseHash: String,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    // MARK: Runs

    /// `startRun(StartRunRequest) -> StartRunReply` plus the terminal `FileHandle` (spec 14.1,
    /// R5). `progress` is a client-exported sink for the progress lines of a Queued run
    /// (`RunProgressSink`). The reply is `(StartRunReply, terminal, error)`.
    func startRun(
        request: Data,
        progress: RunProgressSink,
        reply:
            @escaping @Sendable (
                _ started: Data?, _ terminal: FileHandle?, _ error: Data?
            ) -> Void
    )

    /// `attachRun(runId) -> FileHandle` (spec 14.1, plan ruling T3): one more terminal on a
    /// Running run. The reply is `(terminal, error)`; exactly one is non-nil. A run that is not
    /// Running is refused with `invalidState`. Additive: the protocol version stays 1.
    func attachRun(
        runId: String,
        reply: @escaping @Sendable (_ terminal: FileHandle?, _ error: Data?) -> Void
    )

    /// `stopRun(runId) -> RunSummary`.
    func stopRun(
        runId: String,
        reply: @escaping @Sendable (_ run: Data?, _ error: Data?) -> Void
    )

    /// `listRuns(filter, page) -> [RunSummary]`. `filter` is a JSON `RunListRequest`.
    func listRuns(
        filter: Data,
        reply: @escaping @Sendable (_ runs: Data?, _ error: Data?) -> Void
    )

    /// `getRun(runId) -> RunSummary`.
    func getRun(
        runId: String,
        reply: @escaping @Sendable (_ run: Data?, _ error: Data?) -> Void
    )

    // MARK: Images

    /// `listImages() -> [ImageSummary]`. Read only. Additive: the protocol version stays 1.
    func listImages(
        reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void
    )

    // M2b ruling T14: image builds through the daemon. Additive: the protocol version stays 1.
    // `subscribeBuild` is replaced by `readBuildLog` (amendment C7). `deleteImageVersion` is
    // not built yet: nothing calls it before M6 part b.

    /// `imageStatus(projectId, agentId) -> ImageStatusReply`. `request` is a JSON
    /// `ImageRequest`.
    func imageStatus(
        request: Data,
        reply: @escaping @Sendable (_ status: Data?, _ error: Data?) -> Void
    )

    /// `buildImage(projectId, agentId, trigger) -> BuildStartReply`. `request` is a JSON
    /// `ImageRequest`. The trigger is always `manual`: a client asks for this build.
    func buildImage(
        request: Data,
        reply: @escaping @Sendable (_ started: Data?, _ error: Data?) -> Void
    )

    /// `buildBase(baseDefinition, agentId) -> BuildStartReply`. `request` is a JSON
    /// `BuildBaseRequest`.
    func buildBase(
        request: Data,
        reply: @escaping @Sendable (_ started: Data?, _ error: Data?) -> Void
    )

    /// `cancelBuild(buildId) -> BuildSummary`.
    func cancelBuild(
        buildId: String,
        reply: @escaping @Sendable (_ build: Data?, _ error: Data?) -> Void
    )

    /// `listBuilds(filter) -> [BuildSummary]`. `filter` is a JSON `BuildListRequest`; empty
    /// data means the default one.
    func listBuilds(
        filter: Data,
        reply: @escaping @Sendable (_ builds: Data?, _ error: Data?) -> Void
    )

    /// `readBuildLog(buildId, offset) -> BuildLogChunk` (amendment C7): at most 64 KiB of the
    /// log from `offset`, the next offset and whether the build has ended.
    func readBuildLog(
        buildId: String,
        offset: Int,
        reply: @escaping @Sendable (_ chunk: Data?, _ error: Data?) -> Void
    )
}

/// The sink the client exports for `startRun`. The daemon calls it with a JSON `RunProgress`
/// for each line of progress while the run is Queued behind an image build.
@objc(AviaryRunProgressSink)
public protocol RunProgressSink {
    func runProgress(_ line: Data)
}
