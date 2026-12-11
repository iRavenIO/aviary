import Foundation

// The XPC call `takeMacVersion` (next version plan, stage E, task E6): one file changed on both
// sides takes the Mac's version. Protocol 40.

/// `takeMacVersion(request:reply:)`: the run and the Mac file, absolute, as the notice's
/// `conflicts` names it.
public struct TakeMacVersionRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var path: String

    public init(runId: String, path: String) {
        self.runId = runId
        self.path = path
    }

    /// The first rule the path breaks, as an `invalidState` error; nil when it is sound. It must
    /// be absolute, within the notice's length, without a control character and without a `..`
    /// part.
    public var violation: AviaryError? {
        guard MacCopyChange.isValidConflict(path) else {
            return AviaryError(.invalidState, message: "The path is not valid.")
        }
        if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            return AviaryError(.invalidState, message: "The path must not contain \"..\".")
        }
        return nil
    }
}

/// The reply: the path that now holds the Mac's version on both sides.
public struct TakeMacVersionReply: Codable, Sendable, Equatable {
    public var runId: String
    public var path: String

    public init(runId: String, path: String) {
        self.runId = runId
        self.path = path
    }
}
