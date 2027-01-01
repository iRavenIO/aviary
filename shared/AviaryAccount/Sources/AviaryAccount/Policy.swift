import Foundation
import Odin

/// Why a fetch of the policy failed.
public enum PolicyFetchFailure: String, Sendable, Equatable {
    case notReachable
    case refusedByServer
    case serverFault
    case tooLarge
    /// The server has no documents at all: it is older than Odin 0.6.0, or it is not Odin.
    case noDocuments
}

/// What the server answered to the question for its policy document.
public enum PolicyAnswer: Sendable, Equatable {
    case document(Data, etag: String?)
    case notChanged
    /// The server has no policy: it says so (204), or it names no such document (404 `document_unknown`).
    case none
    /// The session of this device is over.
    case notSignedIn
    case failed(PolicyFetchFailure)
}

/// Fetches the policy document. It never decides whether a policy is good.
public protocol PolicySource: Sendable {
    /// `etag` is the tag of the document that was last handed on, or nil.
    func fetch(etag: String?) async -> PolicyAnswer
}

/// What the daemon holds of the server's policy.
public enum PolicyHeld: Sendable, Equatable {
    case document
    /// No document, also when the daemon does not answer.
    case none
    /// A document should be in force and none can be read: a refused one with none before it.
    case unreadable
}

/// The daemon, as the app connects it. Each call answers whether it was kept: a call that was not
/// is made again, unless a newer one was made since.
public protocol PolicyReceiver: Sendable {
    /// Nil: the server has no policy.
    func take(_ document: Data?, from server: URL, fetchedAt: Date) async -> Bool
    /// Somebody is signed in, but the policy could not be fetched.
    func reportFetchFailure(_ reason: PolicyFetchFailure, from server: URL, at: Date) async -> Bool
    /// Nobody is signed in: the server's document holds no more for new runs.
    func forget(server: URL) async -> Bool
    func held() async -> PolicyHeld
    /// The server was asked and its document is the same: nothing is handed over.
    func unchanged() async
}

/// The route of the request to Odin, through the library's own transport and token.
struct OdinPolicySource: PolicySource {
    static let path = "/odin/v1/documents/aviary.policy"
    /// The one limit, here and in the daemon. It is also the limit of every answer of the client.
    static let mostBytes = 1 << 20
    /// The one code by which the server promises that it names no such document.
    private static let unknown = "document_unknown"

    let client: OdinClient

    func fetch(etag: String?) async -> PolicyAnswer {
        guard client.auth.user != nil else { return .notSignedIn }
        var request = RawRequest(method: "GET", path: Self.path)
        if let etag { request.headers["If-None-Match"] = etag }
        do {
            let answer = try await client.http.send(request)
            switch answer.status {
            // The document is empty, or was never written.
            case 204: return .none
            case 200 where answer.body.count > Self.mostBytes: return .failed(.tooLarge)
            case 200 where !answer.body.isEmpty:
                return .document(answer.body, etag: answer.headers["etag"])
            default: return .failed(.serverFault)
            }
        } catch let error as OdinError {
            // Only a session that is gone counts as signed out. A refusal of this one route does not.
            if client.auth.user == nil { return .notSignedIn }
            if error.reason == .answerTooLarge { return .failed(.tooLarge) }
            switch error.status {
            case 304 where etag != nil: return .notChanged
            case 401, 403: return .failed(.refusedByServer)
            case 404 where error.code == Self.unknown: return .none
            // Any other 404, of an older server, a proxy or a wrong address, must not lift the rules
            // of a company.
            case 404: return .failed(.noDocuments)
            case 0: return .failed(.notReachable)
            default: return .failed(.serverFault)
            }
        } catch {
            return .failed(.notReachable)
        }
    }
}
