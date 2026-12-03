import Foundation

/// `deleteRun(runId)`: deletes an ended run and all of its data (ruling E80). Protocol 9.
public struct DeleteRunRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// The reply of `deleteRun`.
public struct DeleteRunReply: Codable, Sendable, Equatable {
    /// The id of the run that was deleted.
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}
