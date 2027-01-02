import AviaryChanges
import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation

extension ChangeService: ChangeManaging {}

/// The run coordinator starts and stops the share watcher through this.
extension FileHistoryService: RunHistoryWatching {}

/// The XPC boundary checks of the Changes methods. Each id must have the form the
/// daemon makes (a run id, or a lowercase UUID); anything else is answered as unknown and is
/// never echoed. A path must be a relative path of at most `Limit.pathBytes` bytes without NUL;
/// the service then requires it to be the path of a row of the run's change set.
enum ChangeRequests {
    /// The largest `apply` request. A selection of 200,000 rows of long paths
    /// fits; every other Changes request uses `DaemonAPI.Limit.requestBytes`.
    static let applyRequestBytes = 64 << 20
    /// The most rows one apply selects.
    static let maxSelections = 200_000

    static func changeSet(_ data: Data) throws(AviaryError) -> ChangeSetRequest {
        let request = try decode(ChangeSetRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try changeSetID(request.changeSetId, runId: request.runId)
        if let after = request.after { try path(after) }
        guard (1...ChangeSetRequest.maxLimit).contains(request.limit) else {
            throw AviaryError(
                .invalidState, message: "A page holds 1 to \(ChangeSetRequest.maxLimit) changes.")
        }
        return request
    }

    static func apply(_ data: Data) throws(AviaryError) -> ApplyChangesRequest {
        let request = try decode(ApplyChangesRequest.self, data, limit: applyRequestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try changeSetID(request.changeSetId, runId: request.runId)
        guard request.selections.count <= maxSelections,
            request.resolutions.count <= request.selections.count
        else {
            throw AviaryError(
                .invalidState, message: "An apply selects at most \(maxSelections) changes.")
        }
        for selection in request.selections { try path(selection) }
        for key in request.resolutions.keys { try path(key) }
        return request
    }

    static func discard(_ data: Data) throws(AviaryError) -> ChangeSetRef {
        let request = try decode(ChangeSetRef.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try changeSetID(request.changeSetId, runId: request.runId)
        return request
    }

    static func undo(_ data: Data) throws(AviaryError) -> ApplyRef {
        let request = try decode(ApplyRef.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try id(request.applyId, unknown: applyUnknown)
        return request
    }

    static func resume(_ data: Data) throws(AviaryError) -> ResumeApplyRequest {
        let request = try decode(ResumeApplyRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try id(request.applyId, unknown: applyUnknown)
        return request
    }

    static func fileDiff(_ data: Data) throws(AviaryError) -> FileDiffRequest {
        let request = try decode(FileDiffRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try path(request.path)
        return request
    }

    /// `fileHistory`: a run id and, when given, a path of the usual form. The
    /// service finds the path among the run's stored versions; nothing else is ever opened.
    static func fileHistory(_ data: Data) throws(AviaryError) -> FileHistoryRequest {
        let request = try decode(FileHistoryRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        if let given = request.path { try historyPath(given) }
        return request
    }

    /// `deleteRun`: a run id of the form the daemon makes. Any other text is
    /// answered as an unknown run and is never echoed, so no path, link or odd name reaches
    /// the service.
    static func deleteRun(_ data: Data) throws(AviaryError) -> DeleteRunRequest {
        let request = try decode(DeleteRunRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        let id = try DaemonAPI.runID(request.runId)
        guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        // The external form of an administrator's authorisation, 32 bytes, or none. The service
        // checks that it holds the right, and lets a request without one pass only while the
        // lock is open.
        guard request.authorization.map({ $0.count == 32 }) ?? true else {
            throw AviaryError(
                .invalidState,
                message: "Deleting a run needs an administrator's name and password.")
        }
        return request
    }

    /// `fileVersionDiff`: a run id, a path of the usual form and a version number
    /// that is at least 1.
    static func fileVersionDiff(_ data: Data) throws(AviaryError) -> FileVersionDiffRequest {
        let request = try decode(
            FileVersionDiffRequest.self, data, limit: DaemonAPI.Limit.requestBytes)
        _ = try DaemonAPI.runID(request.runId)
        try historyPath(request.path)
        guard (1...FileVersionStore.maxVersions).contains(request.seq) else {
            throw AviaryError(.notFound, message: "This path has no such version.")
        }
        return request
    }

    // MARK: Checks

    static var changeSetUnknown: AviaryError {
        AviaryError(.notFound, message: "This run has no such change set.")
    }

    static var applyUnknown: AviaryError {
        AviaryError(.notFound, message: "This run has no such apply.")
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data, limit: Int)
        throws(AviaryError) -> T
    {
        guard data.count <= limit else { throw DaemonAPI.tooLarge("The request") }
        return try XPCEnvelope.decode(type, from: data)
    }

    /// A change set or apply id: 1 to `Limit.nameBytes` bytes of lowercase letters, digits and
    /// `-`, the form of the UUIDs the daemon makes.
    static func id(_ text: String, unknown: AviaryError) throws(AviaryError) {
        guard !text.isEmpty, text.utf8.count <= DaemonAPI.Limit.nameBytes,
            text.utf8.allSatisfy({
                ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
                    || ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || $0 == UInt8(ascii: "-")
            })
        else { throw unknown }
    }

    /// A change set id: a UUID of the form `id(_:unknown:)` accepts, or the live change set id
    /// the daemon makes during a run: `live-` followed by the request's
    /// own run id in canonical form (`ChangeServiceLive`). No other shape is accepted.
    static func changeSetID(_ text: String, runId: String) throws(AviaryError) {
        // Compared by byte: String equality would accept canonically equal non-ASCII text.
        let livePrefix = Array("live-".utf8)
        let bytes = Array(text.utf8)
        guard bytes.starts(with: livePrefix) else {
            try id(text, unknown: changeSetUnknown)
            return
        }
        let rest = bytes.dropFirst(livePrefix.count)
        guard bytes.count <= DaemonAPI.Limit.nameBytes, rest.elementsEqual(runId.utf8),
            let run = RunID(rawValue: runId),
            (RunIDPrefix.prefix + run.ulid.string).utf8.elementsEqual(rest)
        else { throw changeSetUnknown }
    }

    /// A path of the history methods: the form the watcher stores, checked by byte. A leading
    /// `/`, so the stored form of a name that is not UTF-8, is not accepted.
    static func historyPath(_ text: String) throws(AviaryError) {
        guard FileVersionStore.isValid(path: text) else {
            throw AviaryError(
                .invalidState, message: "A path must be the path of a file in the workspace.")
        }
    }

    /// A row path: not empty, at most `Limit.pathBytes` bytes, no NUL, and relative. The one
    /// exception to "relative" is the stored form of a name that is not UTF-8
    /// (`/base64:...`), which only ever matches such a row and is never applied.
    static func path(_ text: String) throws(AviaryError) {
        let valid =
            !text.isEmpty && text.utf8.count <= DaemonAPI.Limit.pathBytes
            && !text.utf8.contains(0)
            && (!text.hasPrefix("/") || text.hasPrefix(DiffPath.storedPrefix))
        guard valid else {
            throw AviaryError(
                .invalidState, message: "A path must be the path of a change in the change set.")
        }
    }
}
