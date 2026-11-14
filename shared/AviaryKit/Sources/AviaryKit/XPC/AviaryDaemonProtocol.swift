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
///   `listBuilds`, `subscribeBuild`, `deleteImageVersion`): M1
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
}
