import Foundation

/// The one XPC protocol of the daemon. Arguments and replies are Codable structs
/// sent as JSON `Data`; see `XPCEnvelope`. Every reply has the form `(payload, error)`: exactly
/// one is non-nil, and `error` is a JSON `AviaryError`.
///
/// Declared in M0: the Session group and the Projects and configuration group. The other groups
/// of 14.1 are added when they are needed:
///
/// - Runs (`previewRun`, `startRun`, `attachRun`, `stopRun`, `pauseRun`, `resumeRun`): M2;
///   `openShell`
/// - Reading (`listRuns`, `getRun`, `events`, `subscribe`, `metrics`, `connections`, `exchanges`,
///   `logs`, `fileTree`, `fileDiff`): M2 to M5
/// - Changes (`changeSets`, `changeSet`, `apply`, `discard`, `undo`, `directChanges`): M3
/// - Projects, the rest (`listProjects`, `getProject`, `addProject`, `subscribeConfig`): M2
/// - Images and builds (`listImages`, `imageStatus`, `buildImage`, `buildBase`, `cancelBuild`,
///   `listBuilds`, `subscribeBuild`, `deleteImageVersion`): `listImages` in M6 part a, the
///   build methods in M2b (`readBuildLog` in place of `subscribeBuild`)
/// - VMs (`listVMs`, `stopVM`, `prepareWarmVM`): M1
/// - Credentials and agents (`credentials`, `testCredential`, `listAgents`, `getAgent`): M2;
///   in M3 `setCredential`, `removeCredential` and `listCredentials`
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
    // How "none" is spelled across XPC; an empty string is the plainest.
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

    /// `startRun(StartRunRequest) -> StartRunReply` plus the terminal `FileHandle`. `progress` is a client-exported sink for the progress lines of a Queued run
    /// (`RunProgressSink`). The reply is `(StartRunReply, terminal, error)`. Protocol 17: the request may carry `ports`, `deny`, `blockAddresses`,
    /// `blockCountries` and `bypass` for the run level; the run's events may carry
    /// `PortForwardState`. Protocol 18: the request may carry `contextSize`.
    func startRun(
        request: Data,
        progress: RunProgressSink,
        reply:
            @escaping @Sendable (
                _ started: Data?, _ terminal: FileHandle?, _ error: Data?
            ) -> Void
    )

    /// `attachRun(runId) -> FileHandle`: one more terminal on a
    /// Running run. The reply is `(terminal, error)`; exactly one is non-nil. A run that is not
    /// Running is refused with `invalidState`. Additive: the protocol version stays 1.
    func attachRun(
        runId: String,
        reply: @escaping @Sendable (_ terminal: FileHandle?, _ error: Data?) -> Void
    )

    /// `openShell(runId, rows, columns) -> FileHandle`: one
    /// shell terminal in the VM of a Running run. The handle carries `TerminalFrame`s as the
    /// one of `attachRun` does; the guest starts `/bin/bash -l` at the given size. A run on
    /// standby is woken first. Not recorded. At most `ShellLimits.perRun` shells a run; rows
    /// and columns in `ShellLimits.dimension`. A run that is not Running is refused with
    /// `invalidState`, one at its limit with `capacity`. The reply is `(shell, error)`; exactly
    /// one is non-nil. Protocol 14.
    func openShell(
        runId: String,
        rows: Int,
        columns: Int,
        reply: @escaping @Sendable (_ shell: FileHandle?, _ error: Data?) -> Void
    )

    /// `openSSH(runId) -> FileHandle`: one connection to
    /// the SSH gate of a Running run. The handle is a socket; the bytes on it are SSH, which the
    /// daemon relays to the guest in both directions until either side closes. A run on standby
    /// is woken first. A run that is not Running, or has no SSH gate, is refused with
    /// `invalidState`, one with four connections open with `capacity`. The reply is
    /// `(connection, error)`; exactly one is non-nil.
    func openSSH(
        runId: String,
        reply: @escaping @Sendable (_ connection: FileHandle?, _ error: Data?) -> Void
    )

    /// `openDesktopSSH() -> FileHandle`: as `openSSH`, for
    /// the user's Desktop run, which the daemon starts when none is Running. The reply is
    /// `(connection, error)`; exactly one is non-nil.
    func openDesktopSSH(
        reply: @escaping @Sendable (_ connection: FileHandle?, _ error: Data?) -> Void
    )

    /// `sshKeyPath() -> SSHKeyPathReply`: the path of the
    /// person's private SSH key for the SSH gate. The daemon makes the pair when it is missing.
    /// `aviary ssh-config` prints the path; no key byte crosses this call.
    func sshKeyPath(reply: @escaping @Sendable (_ path: Data?, _ error: Data?) -> Void)

    /// `desktopRoots() -> DesktopRootsReply`: the folders
    /// the Desktop run shares at its next start, and whether the person's own list is in force.
    func desktopRoots(reply: @escaping @Sendable (_ roots: Data?, _ error: Data?) -> Void)

    /// `setDesktopRoots(roots) -> DesktopRootsReply`:
    /// `roots` is the JSON of a list of absolute paths. The daemon checks each as the Desktop run
    /// does and refuses with its message, writing nothing. An empty list removes the person's
    /// list, so the default applies again. The folders count at the next start of the run.
    func setDesktopRoots(
        roots: Data,
        reply: @escaping @Sendable (_ roots: Data?, _ error: Data?) -> Void
    )

    /// `removeDesktopWritable(path) -> DesktopRootsReply`:
    /// takes one folder out of the list Claude Desktop can always change. The folder counts
    /// from the next start of the Desktop run.
    func removeDesktopWritable(
        path: String,
        reply: @escaping @Sendable (_ roots: Data?, _ error: Data?) -> Void
    )

    /// `resumeLog() -> ResumeLogReply`: the person's Resume of a failed log with
    /// no run to resume, as when only an image build is paused.
    func resumeLog(reply: @escaping @Sendable (Data?, Data?) -> Void)

    /// `stopRun(runId) -> RunSummary`.
    func stopRun(
        runId: String,
        reply: @escaping @Sendable (_ run: Data?, _ error: Data?) -> Void
    )

    /// `pauseRun(runId) -> RunSummary`: Pause by hand puts a Running run on standby at
    /// once. A frame from a terminal, an attach or a Stop wakes it. A run on standby already is
    /// left as it is. A run that is not Running is refused with `invalidState`, an unknown one
    /// with `notFound`. Protocol 11.
    func pauseRun(
        runId: String,
        reply: @escaping @Sendable (_ run: Data?, _ error: Data?) -> Void
    )

    /// `setRunLabel(request) -> RunSummary`. `request` is a JSON `SetRunLabelRequest`.
    func setRunLabel(
        _ request: Data,
        reply: @escaping @Sendable (_ run: Data?, _ error: Data?) -> Void
    )

    /// `setKeepRunning(request) -> RunSummary`. `request` is a JSON `SetKeepRunningRequest`. Refused for an ended run, the Desktop run, an unknown rule and a key
    /// the policy locks. Protocol 53.
    func setKeepRunning(
        _ request: Data,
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

    /// `runResult(runId) -> RunResultReply`. Read only. Refused for a run
    /// that has not ended. Protocol 55.
    func runResult(
        runId: String,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    // MARK: Images

    /// `listImages() -> ImageListReply`. Read only. Before protocol 16 the reply was a bare
    /// array of `ImageSummary`. Protocol 15: a base row carries `baseState`, and a base the daemon would
    /// build but has no version of is listed as missing. Protocol 16: the reply is an
    /// object that also carries `images.autoRebuild` of the Global configuration.
    func listImages(
        reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void
    )

    // Image builds through the daemon. Additive: the protocol version stays 1.
    // `subscribeBuild` is replaced by `readBuildLog`. `deleteImageVersion` is
    // not built yet: nothing calls it before M6 part b.

    /// `imageStatus(projectId, agentId) -> ImageStatusReply`. `request` is a JSON
    /// `ImageRequest`.
    func imageStatus(
        request: Data,
        reply: @escaping @Sendable (_ status: Data?, _ error: Data?) -> Void
    )

    /// `buildImage(projectId, agentId, trigger) -> BuildStartReply`. `request` is a JSON
    /// `ImageRequest`. The trigger is always `manual`: a client asks for this build. When the
    /// base image is missing, the build in the reply is the base's, of kind `base`; the client
    /// asks again once it has ended.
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

    /// `readBuildLog(buildId, offset) -> BuildLogChunk`: at most 64 KiB of the
    /// log from `offset`, the next offset and whether the build has ended.
    func readBuildLog(
        buildId: String,
        offset: Int,
        reply: @escaping @Sendable (_ chunk: Data?, _ error: Data?) -> Void
    )

    // MARK: Credentials. Additive: the protocol version stays 1.

    /// `setCredential(SetCredentialRequest, secret) -> CredentialSummary`. `request` is a JSON
    /// `SetCredentialRequest`. `secret` is the secret's bytes, apart from the JSON so it is
    /// never part of an encoded value; the daemon never sends it back, logs it or puts it in
    /// an error.
    func setCredential(
        request: Data,
        secret: Data,
        reply: @escaping @Sendable (_ credential: Data?, _ error: Data?) -> Void
    )

    /// `removeCredential(slot) -> CredentialRemoved`. Removes the record and the secret.
    func removeCredential(
        slot: String,
        reply: @escaping @Sendable (_ removed: Data?, _ error: Data?) -> Void
    )

    /// `listCredentials() -> [CredentialSummary]`. Never holds a secret.
    func listCredentials(
        reply: @escaping @Sendable (_ credentials: Data?, _ error: Data?) -> Void
    )

    // MARK: Allow (13.8). Protocol 1; `runPolicy` and `removeRule` came
    // with protocol 4.

    /// `allowRule(AllowRuleRequest) -> AllowRuleReply`: adds one allow rule to a Running or ended run
    /// and to its project's configuration file.
    func allowRule(
        request: Data,
        reply: @escaping @Sendable (_ added: Data?, _ error: Data?) -> Void
    )

    /// `runPolicy(RunPolicyRequest) -> RunPolicyReply`: what a run may do, read only. It never holds a secret, a placeholder or a header format.
    func runPolicy(
        request: Data,
        reply: @escaping @Sendable (_ policy: Data?, _ error: Data?) -> Void
    )

    /// `setNetworkMode(SetNetworkModeRequest) -> SetNetworkModeReply`: switches the network mode
    /// of a live run for the run only. Protocol 5.
    func setNetworkMode(
        request: Data,
        reply: @escaping @Sendable (_ mode: Data?, _ error: Data?) -> Void
    )

    /// `setAgentPermissions(SetAgentPermissionsRequest) -> SetAgentPermissionsReply`: saves the
    /// agent's permission setting for the project; it holds from the next start of the agent. Protocol 5.
    func setAgentPermissions(
        request: Data,
        reply: @escaping @Sendable (_ mode: Data?, _ error: Data?) -> Void
    )

    /// `runSettings(RunSettingsRequest) -> RunSettingsReply`: the rows of the run's Settings tab,
    /// each with its value, the level it came from and whether it can be saved for the project. Read only. Protocol 16.
    func runSettings(
        request: Data,
        reply: @escaping @Sendable (_ settings: Data?, _ error: Data?) -> Void
    )

    /// `setProjectSetting(SetProjectSettingRequest) -> SetProjectSettingReply`: saves one key of
    /// a fixed list in the run's project file; it holds from the next start or Resume, never for
    /// a running run. Protocol 16. Protocol 17: the keys
    /// of ports, the firewall and the bypass list, each list key with its own form check.
    /// Protocol 18: the keys `run.context.*` and `auto.*`.
    func setProjectSetting(
        request: Data,
        reply: @escaping @Sendable (_ setting: Data?, _ error: Data?) -> Void
    )

    /// `accessRequests(AccessRequestsRequest) -> [AccessRequest]`: the open access requests of
    /// one run, or of all runs when `runId` is nil. Read only.
    /// Protocol 39.
    func accessRequests(
        request: Data,
        reply: @escaping @Sendable (_ requests: Data?, _ error: Data?) -> Void
    )

    /// `answerAccessRequest(AnswerAccessRequestRequest) -> AccessRequest`: answers one open
    /// request and returns it. An id that is not open is `notFound`. Protocol 39.
    func answerAccessRequest(
        request: Data,
        reply: @escaping @Sendable (_ answered: Data?, _ error: Data?) -> Void
    )

    /// `takeMacVersion(TakeMacVersionRequest) -> TakeMacVersionReply`: one file of a run's Mac
    /// folder that changed on both sides takes the Mac's version in the workspace and the
    /// baseline. The path must be one the run's latest notice lists. A
    /// run that is not active or a path that is not a conflict is `invalidState`. Protocol 40.
    func takeMacVersion(
        request: Data,
        reply: @escaping @Sendable (_ taken: Data?, _ error: Data?) -> Void
    )

    /// `importFiles(ImportFilesRequest, files) -> ImportFilesReply`: copies files into the inbox
    /// of a Running run, `vms/<vm-id>/share/inbox/`, which the guest sees as
    /// `/mnt/share/inbox/`. `files` are open file handles, one for
    /// each name of the request and in the same order; the daemon never takes a path. Only
    /// regular files, at most 20 a call, 100 MB a file and 1 GB in the inbox. The reply holds
    /// the guest paths in the order of the files. Protocol 13.
    func importFiles(
        request: Data,
        files: [FileHandle],
        reply: @escaping @Sendable (_ imported: Data?, _ error: Data?) -> Void
    )

    /// `removeRule(RemoveRuleRequest) -> RemoveRuleReply`: takes a rule that was added during a
    /// live run out of its gateway and out of the project's file.
    func removeRule(
        request: Data,
        reply: @escaping @Sendable (_ removed: Data?, _ error: Data?) -> Void
    )

    // MARK: Changes. Protocol 2.

    /// `changeSets(runId) -> [ChangeSetSummary]`.
    func changeSets(
        runId: String,
        reply: @escaping @Sendable (_ changeSets: Data?, _ error: Data?) -> Void
    )

    /// `changeSet(ChangeSetRequest) -> ChangeSetPage`.
    func changeSet(
        request: Data,
        reply: @escaping @Sendable (_ page: Data?, _ error: Data?) -> Void
    )

    /// `apply(ApplyChangesRequest) -> ApplyResult`.
    func apply(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `discard(ChangeSetRef) -> ChangeSetSummary`: every pending row becomes `discarded`.
    func discard(
        request: Data,
        reply: @escaping @Sendable (_ changeSet: Data?, _ error: Data?) -> Void
    )

    /// `undo(ApplyRef) -> ApplyResult`: the run's latest apply that is not undone.
    func undo(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `fileDiff(FileDiffRequest) -> FileDiffReply`.
    func fileDiff(
        request: Data,
        reply: @escaping @Sendable (_ diff: Data?, _ error: Data?) -> Void
    )

    /// `fileHistory(FileHistoryRequest) -> FileHistoryReply`. Protocol 7.
    func fileHistory(
        request: Data,
        reply: @escaping @Sendable (_ history: Data?, _ error: Data?) -> Void
    )

    /// `fileVersionDiff(FileVersionDiffRequest) -> FileDiffReply`. Protocol 7.
    func fileVersionDiff(
        request: Data,
        reply: @escaping @Sendable (_ diff: Data?, _ error: Data?) -> Void
    )

    /// `deleteRun(DeleteRunRequest) -> DeleteRunReply`: deletes an ended run and all of its
    /// data. Protocol 9.
    func deleteRun(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `runDiskUse(runId) -> RunDiskUseReply`: measures an ended run's real size, stores it and
    /// returns it. Refused for a run that is not over or is being deleted.
    /// Protocol 10.
    func runDiskUse(
        runId: String,
        reply: @escaping @Sendable (_ use: Data?, _ error: Data?) -> Void
    )

    /// `runMemory(runId) -> RunMemoryReply`: the memory files of the run's project and agent
    /// from the saved agent state. Read only; memory paths only; capped. Protocol 47.
    func runMemory(
        runId: String,
        reply: @escaping @Sendable (_ memory: Data?, _ error: Data?) -> Void
    )

    /// `resealLog() -> ResealLogReply`: appends a new seal over every run head and the
    /// installation head with the present keys. Protocol 50.
    func resealLog(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `logKeys() -> LogKeysReply`: the public seal keys of the daemon's key store, which a
    /// verifier trusts. Protocol 50.
    func logKeys(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `logMarks() -> LogMarksReply`: how the log stands against the marks of the newest sealed
    /// heads. Read only. Protocol 58.
    func logMarks(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `acceptRestore(AcceptRestoreRequest) -> LogMarksReply`: a person accepts an older log after
    /// a restore. Refused without an administrator's authorisation. Protocol 58.
    func acceptRestore(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `sshKey(SSHKeyRequest, passphrase) -> SSHKeyState`: reads, chooses or removes the SSH key
    /// of the runs. The passphrase is empty when there is none. Protocol 68.
    func sshKey(
        request: Data, passphrase: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `places(PlacesRequest) -> PlacesReply`: lists the clusters the person added, after it added
    /// or removed one. Protocol 70.
    func places(
        request: Data,
        reply: @escaping @Sendable (_ places: Data?, _ error: Data?) -> Void
    )

    /// `runFolder(RunFolderRequest) -> RunFolderReply`: decides what waits in the live copy of a
    /// run on a cluster, or undoes what the run changed in the folder. Protocol 70.
    func runFolder(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `actionLock(ActionLockRequest) -> ActionLockState`: reads, opens or closes the lock before
    /// the actions that need an administrator's password, or sets its minutes. Protocol 66.
    func actionLock(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `configKeys() -> ConfigKeysReply`: every key of class policy or preference with its value
    /// folded from the default, the policy's default, Global and the policy. Needs no
    /// run. Read only. Protocol 52.
    func configKeys(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `takeServerPolicy(TakeServerPolicyRequest) -> ServerPolicyReply`: judges a server's
    /// document and keeps it when it is taken (ADR 0015). A refused document is an answer, not
    /// an error. Protocol 63.
    func takeServerPolicy(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `reportFetchFailure(ReportFetchFailureRequest) -> ServerPolicyReply`: the fetch from
    /// the server in force failed; somebody is signed in to it (ADR 0015). Protocol 64.
    func reportFetchFailure(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `forgetServerPolicy() -> ServerPolicyReply`: the sign-out. The count of the versions
    /// stays. Protocol 63.
    func forgetServerPolicy(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `serverPolicy() -> ServerPolicyReply`: what is in force. Read only. Protocol 63.
    func serverPolicy(
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `exportRun(ExportRunRequest) -> ExportRunReply`: the inputs of the log verifier for one
    /// run. Read only. Protocol 51.
    func exportRun(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `noteExport(NoteExportRequest) -> NoteExportReply`: writes the installation log entry of
    /// an export. Protocol 51.
    func noteExport(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `runTools(RunToolsRequest) -> RunToolsReply`: reads or saves the run's choice of MCP
    /// servers to switch off; read when the agent starts again. Protocol 48.
    func runTools(
        request: Data,
        reply: @escaping @Sendable (_ tools: Data?, _ error: Data?) -> Void
    )

    /// `resumeApply(ResumeApplyRequest) -> ApplyResult`: Finish or Undo of an interrupted
    /// apply.
    func resumeApply(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    // MARK: Events. Protocol 3.

    /// `events(EventsRequest) -> EventsPage`: a run's events after an id, or the newest N.
    func events(
        request: Data,
        reply: @escaping @Sendable (_ page: Data?, _ error: Data?) -> Void
    )

    /// `eventBlob(EventBlobRequest) -> EventBlobReply`: one blob an event names, at most 4 MiB. Protocol 4.
    func eventBlob(
        request: Data,
        reply: @escaping @Sendable (_ blob: Data?, _ error: Data?) -> Void
    )

    /// `allEvents(AllEventsRequest) -> AllEventsPage`: one page of the events of all runs,
    /// newest first, with totals per agent on a first page that asks for them. Read only.
    /// Protocol 25.
    func allEvents(
        request: Data,
        reply: @escaping @Sendable (_ page: Data?, _ error: Data?) -> Void
    )

    /// `networkHosts(NetworkHostsRequest) -> NetworkHostsPage`: one page of the hosts of the
    /// network requests of all runs, newest first. Read only. Protocol 30.
    func networkHosts(
        request: Data,
        reply: @escaping @Sendable (_ page: Data?, _ error: Data?) -> Void
    )

    /// `networkCoverage(runId) -> NetworkCoverage`: the counts of the coverage strip.
    func networkCoverage(
        runId: String,
        reply: @escaping @Sendable (_ coverage: Data?, _ error: Data?) -> Void
    )

    // MARK: Advice. Protocol 19.

    // MARK: Context commands. Protocol 20.

    // MARK: Sign-in ways. Protocol 21.

    /// `signInWays(SignInWaysRequest) -> SignInWaysReply`: the ways the agent's definition gives
    /// to sign in, each with whether it holds a secret. Never holds a secret.
    func signInWays(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    // MARK: Context files. Protocol 22.

    /// `contextFiles(ContextFilesRequest) -> ContextFilesReply`: the context entries of a
    /// Running run's agent definition, each with the guest's listing.
    func contextFiles(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    /// `readContextFile(ContextFileRequest) -> ContextFileReply`: the start of one file of a
    /// context entry, by the entry's id and the file's number in its listing.
    func readContextFile(
        request: Data,
        reply: @escaping @Sendable (_ result: Data?, _ error: Data?) -> Void
    )

    // MARK: Advice order and undo. Protocol 23.

    // MARK: Golden images. Protocol 26.
    //
    // Every request and id is checked in AviaryKit and again in the daemon: ids by their
    // `PrefixedID` parse (`cimg_`, `build_`), tags by `CustomImageTag`, project roots by
    // `CustomImageLimits.checkProjectRoot` and then the daemon's path rule, rows and columns by
    // `ShellLimits`. The calls that answer nothing reply a `CustomImageDone`.

    /// `listCustomImages(ListCustomImagesRequest) -> [CustomImageSummary]`.
    func listCustomImages(
        request: Data,
        reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void
    )

    /// `startImageSession(StartImageSessionRequest) -> ImageSessionStarted`.
    func startImageSession(
        request: Data,
        reply: @escaping @Sendable (_ started: Data?, _ error: Data?) -> Void
    )

    /// `imageSessionStatus(sessionId) -> ImageSessionStatusReply`.
    func imageSessionStatus(
        sessionId: String,
        reply: @escaping @Sendable (_ status: Data?, _ error: Data?) -> Void
    )

    /// `openImageSessionShell(sessionId, rows, columns) -> FileHandle`: a root shell in the
    /// session VM, carried as the one of `openShell`. Refused for an id that is not a session
    /// in the `ready` state. The reply is `(shell, error)`; exactly one is non-nil.
    func openImageSessionShell(
        sessionId: String,
        rows: Int,
        columns: Int,
        reply: @escaping @Sendable (_ shell: FileHandle?, _ error: Data?) -> Void
    )

    /// `createCustomImage(CreateCustomImageRequest) -> CreateCustomImageReply`.
    func createCustomImage(
        request: Data,
        reply: @escaping @Sendable (_ created: Data?, _ error: Data?) -> Void
    )

    /// `cancelImageSession(sessionId) -> CustomImageDone`.
    func cancelImageSession(
        sessionId: String,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `renameCustomImageTag(RenameCustomImageTagRequest) -> CustomImageDone`.
    func renameCustomImageTag(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `deleteCustomImage(imageId) -> CustomImageDone`. Refused while a run uses it.
    func deleteCustomImage(
        imageId: String,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `setCustomImageChoice(SetCustomImageChoiceRequest) -> CustomImageDone`.
    func setCustomImageChoice(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    // MARK: MCP servers. Protocol 33.

    /// `mcpServers(McpServersRequest) -> McpServersReply`. Read only; a row carries whether a
    /// server has a secret, never the value.
    func mcpServers(
        request: Data,
        reply: @escaping @Sendable (_ servers: Data?, _ error: Data?) -> Void
    )

    /// `setMcpServerWay(SetMcpServerWayRequest) -> McpServerWayDone`.
    func setMcpServerWay(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    // MARK: Memory. Protocol 35.

    /// `memoryOverview(MemoryOverviewRequest) -> MemoryOverviewReply`. Read only: the memory files of each project and agent, read from the sealed state.
    func memoryOverview(
        request: Data,
        reply: @escaping @Sendable (_ overview: Data?, _ error: Data?) -> Void
    )

    /// `readMemoryFile(ReadMemoryFileRequest) -> MemoryFileReply`. Read only, cut at `MemoryLimits.maxTextBytes`.
    func readMemoryFile(
        request: Data,
        reply: @escaping @Sendable (_ file: Data?, _ error: Data?) -> Void
    )

    /// `memoryLinks(MemoryLinksRequest) -> MemoryLinksReply`. Read only.
    func memoryLinks(
        request: Data,
        reply: @escaping @Sendable (_ links: Data?, _ error: Data?) -> Void
    )

    /// `setMemoryLink(SetMemoryLinkRequest) -> MemoryLinkDone`. A link between projects needs every project confirmed.
    func setMemoryLink(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `memoryProposals(MemoryProposalsRequest) -> MemoryProposalsReply`. Read only.
    func memoryProposals(
        request: Data,
        reply: @escaping @Sendable (_ proposals: Data?, _ error: Data?) -> Void
    )

    /// `decideMemoryProposal(DecideMemoryProposalRequest) -> MemoryProposalDone`. Nothing changes a notebook without this call.
    func decideMemoryProposal(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    // MARK: Containers. Protocol 43.

    /// `containers(ContainersRequest) -> ContainersReply`: the last container list of a run.
    /// A call keeps the list coming from the run's VM for about ten seconds.
    func containers(
        request: Data,
        reply: @escaping @Sendable (_ containers: Data?, _ error: Data?) -> Void
    )

    /// `containerLog(ContainerLogRequest) -> ContainerLogReply`: at most 256 KiB of a
    /// container's log after a sequence. A call keeps the log coming for about ten seconds.
    func containerLog(
        request: Data,
        reply: @escaping @Sendable (_ log: Data?, _ error: Data?) -> Void
    )

    /// `containerAction(ContainerActionRequest) -> ContainerActionReply`: start, stop,
    /// restart or remove a container of the last list.
    func containerAction(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `containerImages() -> ContainerImagesReply`: the Mac's container image cache.
    func containerImages(reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void)

    /// `removeContainerImage(RemoveContainerImageRequest) -> ContainerImagesReply`.
    func removeContainerImage(
        request: Data,
        reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void
    )

    /// `clearContainerImages() -> ContainerImagesReply`: empties the cache.
    func clearContainerImages(
        reply: @escaping @Sendable (_ images: Data?, _ error: Data?) -> Void)

    // MARK: The agent browser. Protocol 46. Every call needs a
    // Running run.

    /// `browserState(BrowserStateRequest) -> BrowserStateReply`: the run's tabs, focus, dialog, downloads and lock, and the number of the latest picture. A guest older than protocol 13 answers `supported: false`.
    func browserState(
        request: Data,
        reply: @escaping @Sendable (_ state: Data?, _ error: Data?) -> Void
    )

    /// `browserWatch(BrowserWatchRequest) -> BrowserDoneReply`: show one tab in pictures of a size; the first watch starts the run's browser.
    func browserWatch(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserFrames(BrowserFramesRequest) -> BrowserFramesReply`: the latest picture only, when it is newer than `afterSeq`. Never waits.
    func browserFrames(
        request: Data,
        reply: @escaping @Sendable (_ frames: Data?, _ error: Data?) -> Void
    )

    /// `browserInput(BrowserInputRequest) -> BrowserDoneReply`: one mouse, wheel, key or text event of the person.
    func browserInput(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserAction(BrowserActionRequest) -> BrowserDoneReply`: a new, closed, activated or moved tab, a navigation, or a download moved to the project.
    func browserAction(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserDialogAnswer(BrowserDialogAnswerRequest) -> BrowserDoneReply`: the person's answer to a JavaScript dialog.
    func browserDialogAnswer(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserFileChooserAnswer(BrowserFileChooserAnswerRequest) -> BrowserDoneReply`: the person's answer to a file chooser.
    func browserFileChooserAnswer(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserAuthAnswer(BrowserAuthAnswerRequest) -> BrowserDoneReply`: the answer to an HTTP sign-in request.
    func browserAuthAnswer(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserSecret(BrowserSecretRequest) -> BrowserDoneReply`: a password the person typed for the agent browser.
    func browserSecret(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserSignIns(BrowserSignInsRequest) -> BrowserSignInsReply`: the kept sign-ins and how long they stay.
    func browserSignIns(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserSignInsRemove(BrowserSignInsRemoveRequest) -> BrowserSignInsRemoveReply`: clears a scope or one site of it.
    func browserSignInsRemove(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )

    /// `browserLock(BrowserLockRequest) -> BrowserDoneReply`: the person takes or gives back the browser.
    func browserLock(
        request: Data,
        reply: @escaping @Sendable (_ done: Data?, _ error: Data?) -> Void
    )
}

/// How a credential reaches a request.
public enum CredentialKindName: String, Codable, Sendable, Equatable, CaseIterable {
    /// A header: `header` with the value `format`, where `{secret}` is the secret.
    case header
    /// HTTP basic auth; the secret is the password.
    case basic
}

/// The record part of `setCredential`. The secret travels beside it, never inside it.
public struct SetCredentialRequest: Codable, Sendable, Equatable {
    public var slot: String
    public var label: String
    public var kind: CredentialKindName
    /// The header name, for kind `header`.
    public var header: String?
    /// `<prefix>{secret}`, for kind `header`; `{secret}` when absent.
    public var format: String?
    public var hosts: [String]
    /// The text the slot's placeholder starts with; `avx_ph_` when absent.
    public var placeholderPrefix: String?
    /// The variable of a run that holds the placeholder; nil for a credential that only a rule
    /// names.
    public var variable: String?
    /// The ids of the projects that may use the key; nil for every project. Only with a variable.
    public var projects: [String]?

    public init(
        slot: String, label: String, kind: CredentialKindName, header: String? = nil,
        format: String? = nil, hosts: [String], placeholderPrefix: String? = nil,
        variable: String? = nil, projects: [String]? = nil
    ) {
        self.variable = variable
        self.projects = projects
        self.slot = slot
        self.label = label
        self.kind = kind
        self.header = header
        self.format = format
        self.hosts = hosts
        self.placeholderPrefix = placeholderPrefix
    }
}

/// A credential slot as the daemon shows it. Never holds the secret.
public struct CredentialSummary: Codable, Sendable, Equatable {
    public var slot: String
    public var label: String
    public var kind: CredentialKindName
    /// The header name, lower case; `authorization` for basic auth.
    public var header: String
    /// The text before the secret in the header, such as `Bearer `; empty for basic auth.
    public var formatPrefix: String
    public var hosts: [String]
    public var placeholderPrefix: String
    /// Whether the Keychain holds a secret for the slot.
    public var hasSecret: Bool
    public var createdAt: EpochMicroseconds
    public var lastUsedAt: EpochMicroseconds?
    /// The variable of a key of the person; nil for a sign-in.
    public var variable: String?
    /// The ids of the projects that may use the key; nil for every project.
    public var projects: [String]?

    public init(
        slot: String, label: String, kind: CredentialKindName, header: String,
        formatPrefix: String, hosts: [String], placeholderPrefix: String, hasSecret: Bool,
        createdAt: EpochMicroseconds, lastUsedAt: EpochMicroseconds? = nil,
        variable: String? = nil, projects: [String]? = nil
    ) {
        self.variable = variable
        self.projects = projects
        self.slot = slot
        self.label = label
        self.kind = kind
        self.header = header
        self.formatPrefix = formatPrefix
        self.hosts = hosts
        self.placeholderPrefix = placeholderPrefix
        self.hasSecret = hasSecret
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }
}

/// The reply of `removeCredential`.
public struct CredentialRemoved: Codable, Sendable, Equatable {
    public var slot: String

    public init(slot: String) { self.slot = slot }
}

/// `allowRule`: one rule for a Running or ended run. It needs an id and a host,
/// and may not name a credential or a request schema.
public struct AllowRuleRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var rule: ConfigRule

    public init(runId: String, rule: ConfigRule) {
        self.runId = runId
        self.rule = rule
    }
}

/// The reply of `allowRule`: the rule is in force for the run and saved in `file`.
public struct AllowRuleReply: Codable, Sendable, Equatable {
    public var runId: String
    public var ruleId: String
    /// The project configuration file the rule was saved in.
    public var file: String

    public init(runId: String, ruleId: String, file: String) {
        self.runId = runId
        self.ruleId = ruleId
        self.file = file
    }
}

/// `runPolicy`: the permissions of one run.
public struct RunPolicyRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// One allow rule as `runPolicy` shows it. It never holds a credential's header, format,
/// placeholder or secret; `hasCredential` only says that the rule names a slot.
public struct RunPolicyRule: Codable, Sendable, Equatable {
    public var id: String
    public var host: String
    public var port: Int?
    public var methods: [String]
    public var paths: [String]
    public var hasCredential: Bool
    /// Added by Allow while the run was live, not part of its start configuration.
    public var addedDuringRun: Bool
    /// `removeRule` would take it out. In a live run: added during the run, no credential. For the
    /// next start: on one line of the project file, no credential, not barred by the policy.
    public var removable: Bool

    public init(
        id: String, host: String, port: Int? = nil, methods: [String] = [], paths: [String] = [],
        hasCredential: Bool = false, addedDuringRun: Bool = false, removable: Bool = false
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.methods = methods
        self.paths = paths
        self.hasCredential = hasCredential
        self.addedDuringRun = addedDuringRun
        self.removable = removable
    }
}

/// The reply of `runPolicy`.
public struct RunPolicyReply: Codable, Sendable, Equatable {
    /// True when the numbers come from the run's running gateway; false for an ended run, whose
    /// numbers come from the stored configuration and nothing is removable.
    public var live: Bool
    public var profile: String
    public var networkMode: NetworkMode
    public var rules: [RunPolicyRule]
    /// The names of the credential slots; never a secret or a placeholder.
    public var credentialSlots: [String]
    public var filesystemMode: FilesystemMode
    /// Nil when the filesystem mode is `direct`.
    public var changeApplyMode: ChangeApplyMode?
    /// The agent's permission setting as the project holds it; a change holds from the next
    /// start of the agent.
    public var agentPermissionMode: AgentPermissionMode
    /// True when open network mode fixes the agent's permissions, so a change is refused.
    public var agentPermissionsFixedByOpenMode: Bool
    /// True only for a live run with a running gateway.
    public var networkModeChangeable: Bool
    /// `run.agent.model` as the project file holds it now; nil when not set.
    /// It holds from the next start or Resume. Protocol 12.
    public var agentModel: String?
    /// `run.agent.effort` as the project file holds it now; nil when not set.
    public var agentEffort: String?
    /// The models the agent's definition suggests. Nil when the agent takes no model, so the
    /// app shows no model picker; empty when it takes one but suggests none.
    public var agentModels: [String]?
    /// The effort levels the agent accepts. Nil when the agent takes no effort level, so the
    /// app shows no effort picker.
    public var agentEffortLevels: [String]?
    /// For a run that is not running: the network mode the project file holds, which the run
    /// takes at its next start. Nil for a live run, so the app shows no "next start" picker.
    public var nextStartNetworkMode: NetworkMode?
    /// For a run that is not running: the rules of the Global and the Project file, which the
    /// next start takes besides the profile's own. `removable` says the daemon can take one out
    /// of the project file. Nil for a live run and from an older daemon. Protocol 54.
    public var nextStartRules: [RunPolicyRule]?

    public init(
        live: Bool, profile: String, networkMode: NetworkMode, rules: [RunPolicyRule],
        credentialSlots: [String], filesystemMode: FilesystemMode,
        changeApplyMode: ChangeApplyMode?, agentPermissionMode: AgentPermissionMode,
        agentPermissionsFixedByOpenMode: Bool = false, networkModeChangeable: Bool = false,
        agentModel: String? = nil, agentEffort: String? = nil, agentModels: [String]? = nil,
        agentEffortLevels: [String]? = nil, nextStartNetworkMode: NetworkMode? = nil,
        nextStartRules: [RunPolicyRule]? = nil
    ) {
        self.nextStartRules = nextStartRules
        self.nextStartNetworkMode = nextStartNetworkMode
        self.agentModel = agentModel
        self.agentEffort = agentEffort
        self.agentModels = agentModels
        self.agentEffortLevels = agentEffortLevels
        self.live = live
        self.profile = profile
        self.networkMode = networkMode
        self.rules = rules
        self.credentialSlots = credentialSlots
        self.filesystemMode = filesystemMode
        self.changeApplyMode = changeApplyMode
        self.agentPermissionMode = agentPermissionMode
        self.agentPermissionsFixedByOpenMode = agentPermissionsFixedByOpenMode
        self.networkModeChangeable = networkModeChangeable
    }
}

/// The agent's own permission prompts. `acceptEdits` is in the model, but no
/// agent adapter or configuration value backs it yet, so the daemon refuses it.
public enum AgentPermissionMode: String, Codable, Sendable, Equatable, CaseIterable {
    case ask
    case acceptEdits
    case skip
}

/// The agent's live permission mode as one of its hooks reported it (tier 2;
/// guest protocol 8, XPC protocol 36). The raw values are Claude Code's own words in the hook
/// input's `permission_mode`. Not verified in a VM: these four values;
/// any other value is refused by the guest and by the daemon.
public enum AgentLiveMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case `default`
    case acceptEdits
    case plan
    case bypassPermissions

    /// The live mode a setting of the panel asks for: ask is `default`, skip is
    /// `bypassPermissions`. Nil for `acceptEdits`, which the panel does not offer.
    public init?(setting: AgentPermissionMode) {
        switch setting {
        case .ask: self = .default
        case .skip: self = .bypassPermissions
        case .acceptEdits: return nil
        }
    }

    /// The words the panel shows.
    public var label: String {
        switch self {
        case .default: "Ask"
        case .acceptEdits: "Accept edits"
        case .plan: "Plan"
        case .bypassPermissions: "Allow all"
        }
    }

    /// The most shift+tab presses one live set types.
    public static let maxPresses = 3

    /// The bytes of one shift+tab press: `ESC [ Z`, the only bytes a live set types.
    public static let shiftTab: [UInt8] = [0x1B, 0x5B, 0x5A]

    /// The shift+tab cycle of a session. Not verified in a VM: Claude Code moves `default`,
    /// `acceptEdits`, `plan`, then `bypassPermissions` only when the session started with
    /// the skip flag, then `default` again.
    public static func cycle(bypassInCycle: Bool) -> [AgentLiveMode] {
        bypassInCycle
            ? [.default, .acceptEdits, .plan, .bypassPermissions] : [.default, .acceptEdits, .plan]
    }

    /// The presses from `from` to `to` in the cycle, nil when either is not in it. Zero when
    /// they are the same mode.
    public static func presses(from: AgentLiveMode, to: AgentLiveMode, bypassInCycle: Bool)
        -> Int?
    {
        let cycle = cycle(bypassInCycle: bypassInCycle)
        guard let a = cycle.firstIndex(of: from), let b = cycle.firstIndex(of: to) else {
            return nil
        }
        return (b - a + cycle.count) % cycle.count
    }
}

/// `setNetworkMode`: switch a live run's network mode for the run only.
public struct SetNetworkModeRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var mode: NetworkMode

    public init(runId: String, mode: NetworkMode) {
        self.runId = runId
        self.mode = mode
    }
}

public struct SetNetworkModeReply: Codable, Sendable, Equatable {
    public var runId: String
    public var mode: NetworkMode

    public init(runId: String, mode: NetworkMode) {
        self.runId = runId
        self.mode = mode
    }
}

/// `setAgentPermissions`: save the setting for the run's project.
public struct SetAgentPermissionsRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var mode: AgentPermissionMode

    public init(runId: String, mode: AgentPermissionMode) {
        self.runId = runId
        self.mode = mode
    }
}

public struct SetAgentPermissionsReply: Codable, Sendable, Equatable {
    public var runId: String
    public var mode: AgentPermissionMode
    public var fixedByOpenMode: Bool
    /// For a Running run, the mode shift+tab presses asked the agent
    /// for. It never claims the change worked: the agent confirms it at its next hook, and
    /// `RunSummary.permissionMode` shows what it reported. Nil when nothing was typed.
    /// Protocol 36.
    public var liveAsked: AgentLiveMode?
    /// Why the live mode was not changed now; the setting still applies at the next start.
    /// Nil when presses were typed or the run is not Running. Protocol 36.
    public var liveRefusal: String?

    public init(
        runId: String, mode: AgentPermissionMode, fixedByOpenMode: Bool = false,
        liveAsked: AgentLiveMode? = nil, liveRefusal: String? = nil
    ) {
        self.runId = runId
        self.mode = mode
        self.fixedByOpenMode = fixedByOpenMode
        self.liveAsked = liveAsked
        self.liveRefusal = liveRefusal
    }
}

/// `setAgentModel`: save the agent's model and effort level for the run's project. Each field is optional: nil leaves the value as it is, an empty string removes it from
/// the project file, any other value must be valid for the run's agent or the whole request is
/// refused and nothing is saved.
public struct SetAgentModelRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var model: String?
    public var effort: String?

    public init(runId: String, model: String? = nil, effort: String? = nil) {
        self.runId = runId
        self.model = model
        self.effort = effort
    }
}

/// The reply of `setAgentModel`: the values the project file holds now; nil when not set.
public struct SetAgentModelReply: Codable, Sendable, Equatable {
    public var runId: String
    public var model: String?
    public var effort: String?

    public init(runId: String, model: String? = nil, effort: String? = nil) {
        self.runId = runId
        self.model = model
        self.effort = effort
    }
}

/// `importFiles`: the run and the given names of the files handed over with the call. `names[i]` belongs to the i-th file handle. Only the last part of a name is used, and
/// the daemon reduces it to a safe one; the name never chooses a place.
public struct ImportFilesRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var names: [String]

    public init(runId: String, names: [String]) {
        self.runId = runId
        self.names = names
    }
}

/// The reply of `importFiles`: the guest path of each file, in the order of the request.
public struct ImportFilesReply: Codable, Sendable, Equatable {
    public var runId: String
    public var paths: [String]

    public init(runId: String, paths: [String]) {
        self.runId = runId
        self.paths = paths
    }
}

/// The limits of `importFiles`. Both ends use them: the client to refuse early, the
/// daemon to enforce.
public enum FileImportLimits {
    /// The most files one call takes.
    public static let maxFiles = 20
    /// The largest file: 100 MB.
    public static let maxFileBytes: Int64 = 100 * 1_000_000
    /// The most the inbox holds, the new files included: 1 GB.
    public static let maxInboxBytes: Int64 = 1_000_000_000
    /// The longest name kept, after it was reduced.
    public static let maxNameCharacters = 100
    /// The longest given name the request may carry, in bytes.
    public static let maxGivenNameBytes = 4096
    /// The folder the guest sees the inbox at.
    public static let guestFolder = "/mnt/share/inbox"
}

/// The limits of `openShell`. Both ends use them: the client to refuse early,
/// the daemon to enforce.
public enum ShellLimits {
    /// The rows and the columns a shell may have, at the open and in every later resize.
    public static let dimension: ClosedRange<Int> = 1...1000
    /// The most shells one run may have open at once.
    public static let perRun = 8
    /// The refusal of a size outside `dimension`.
    public static let sizeMessage = "A shell terminal needs 1 to 1000 rows and 1 to 1000 columns."
}

/// `removeRule`: one rule that was added during a live run.
public struct RemoveRuleRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var ruleId: String

    public init(runId: String, ruleId: String) {
        self.runId = runId
        self.ruleId = ruleId
    }
}

/// The reply of `removeRule`: the rule no longer counts for new requests of the run.
public struct RemoveRuleReply: Codable, Sendable, Equatable {
    public var runId: String
    public var ruleId: String
    /// The project file the rule was taken out of; nil when the file did not hold it.
    public var file: String?

    public init(runId: String, ruleId: String, file: String? = nil) {
        self.runId = runId
        self.ruleId = ruleId
        self.file = file
    }
}

/// The reply of `resumeLog`.
public struct ResumeLogReply: Codable, Sendable, Equatable {
    /// Why the log still cannot be written; nil when it works or had not failed.
    public var problem: String?

    public init(problem: String? = nil) { self.problem = problem }
}

/// The sink the client exports for `startRun`. The daemon calls it with a JSON `RunProgress`
/// for each line of progress while the run is Queued behind an image build.
@objc(AviaryRunProgressSink)
public protocol RunProgressSink {
    func runProgress(_ line: Data)
}
