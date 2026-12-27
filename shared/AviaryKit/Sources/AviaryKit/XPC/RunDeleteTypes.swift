import Foundation

/// `deleteRun(runId)`: deletes an ended run and all of its data. Protocol 9.
/// Protocol 49: `authorization` carries the 32-byte external form of an authorisation
/// reference that holds `adminRight`; the daemon refuses a request without it.
public struct DeleteRunRequest: Codable, Sendable, Equatable {
    /// The right the person grants with an administrator's name and password.
    public static let adminRight = "system.privilege.admin"

    public var runId: String
    public var authorization: Data?

    public init(runId: String, authorization: Data? = nil) {
        self.runId = runId
        self.authorization = authorization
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
