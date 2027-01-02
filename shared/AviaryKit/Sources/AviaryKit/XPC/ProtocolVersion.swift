import Foundation

/// The version of the XPC protocol between the app, the CLI and the daemon.
///
/// Both ends compare versions in `hello`. A difference is not negotiated: the app shows
/// `ProtocolVersion.mismatchMessage` and the person restarts Aviary.
public enum ProtocolVersion {
    /// The version this build speaks. Raise it on any change of a method or an envelope.
    // 45: `openSSH` and `StartRunRequest.ssh`.
    // 46: the agent browser's guest port and messages.
    // 47: `runMemory`.
    // 48: `runTools`.
    // 49: `DeleteRunRequest.authorization`.
    // 50: `resealLog` and `logKeys`.
    // 51: `exportRun` and `noteExport`.
    // 52: `configKeys` and the policy fields of `RunSettingRow`.
    // 53: `setKeepRunning`, `StartRunRequest.keepRunning` and `.restart`, and
    // `RunSummary.keepRunning` and `.restartRule`.
    // 54: `RunPolicyReply.nextStartRules`, and `allowRule` and `removeRule` for a run that
    // ended.
    // 55: `StartRunRequest.interaction` and `.life`, and `runResult`.
    // 56: `RunSummary.interaction`, `.life` and `.pauseReason`, `RunResultReply.failureReason`, and
    // `RunResult.messageCut` and `.isUnknown` (review of the whole phase).
    // 57: `Event.actor`.
    // 58: `logMarks` and `acceptRestore`.
    // 59: `RunListRequest.keepRunning`.
    // 61: `resumeLog`.
    // 62: `McpServersReply.sources`, and a row's source is what the daemon names. 60 was never released.
    // 63: `takeServerPolicy`, `forgetServerPolicy` and `serverPolicy` (ADR 0015).
    // 64: `reportFetchFailure`; `kept`, `lastFailure` and `notices` in the policy reply.
    // 65: `ServerFetchFailure.noDocuments`.
    // 66: `actionLock`; `deleteRun` and `acceptRestore` go on without an authorisation while it is open.
    // 67: `setCredential` and `listCredentials` carry a variable and projects.
    // 68: `sshKey`.
    // 69: the access kind `key`.
    // 70: `places`, `runFolder`, `StartRunRequest.place` and `RunSummary.place`.
    public static let current = 70

    /// The text, in Aviary's name.
    public static let mismatchMessage = "Restart Aviary to finish updating"

    /// The error for two sides on different versions.
    public static var mismatchError: AviaryError {
        AviaryError(.invalidState, message: mismatchMessage)
    }

    /// Throws `mismatchError` unless both sides speak the same version.
    public static func check(client: Int, daemon: Int) throws {
        guard client == daemon else { throw mismatchError }
    }
}
