import AviaryKit
import Foundation

/// The XPC boundary checks of the Events methods (M5 task T3), as `ChangeRequests` does for the
/// Changes methods. The request is decoded within `DaemonAPI.Limit.requestBytes`; the run id
/// must have the form the daemon makes, and anything else is answered as an unknown run and is
/// never echoed; the numbers are checked by `EventsRequest.violation`.
enum EventRequests {
    /// The request and its run id, both checked.
    struct Checked {
        let request: EventsRequest
        let run: RunID
    }

    static func events(_ data: Data) throws(AviaryError) -> Checked {
        guard data.count <= DaemonAPI.Limit.requestBytes else {
            throw DaemonAPI.tooLarge("The request")
        }
        let request = try XPCEnvelope.decode(EventsRequest.self, from: data)
        let run = try DaemonAPI.runID(request.runId)
        if let violation = request.violation { throw violation }
        return Checked(request: request, run: run)
    }

    /// The `allEvents` request, checked: its size, its form and its fields. The store checks
    /// the cursor against the filters and the events. Nothing of the request is echoed.
    static func allEvents(_ data: Data) throws(AviaryError) -> AllEventsRequest {
        guard data.count <= DaemonAPI.Limit.requestBytes else {
            throw DaemonAPI.tooLarge("The request")
        }
        let request = try XPCEnvelope.decode(AllEventsRequest.self, from: data)
        if let violation = request.violation { throw violation }
        return request
    }

    /// The `networkHosts` request, checked like `allEvents`: its size, its form and its fields.
    /// The store checks the cursor against the filters. Nothing of the request is echoed.
    static func networkHosts(_ data: Data) throws(AviaryError) -> NetworkHostsRequest {
        guard data.count <= DaemonAPI.Limit.requestBytes else {
            throw DaemonAPI.tooLarge("The request")
        }
        let request = try XPCEnvelope.decode(NetworkHostsRequest.self, from: data)
        if let violation = request.violation { throw violation }
        return request
    }

    /// The request and its run id of `eventBlob`, both checked. A bad name or event id is an
    /// `invalidState` error that does not echo the request.
    struct CheckedBlob {
        let request: EventBlobRequest
        let run: RunID
    }

    static func eventBlob(_ data: Data) throws(AviaryError) -> CheckedBlob {
        guard data.count <= DaemonAPI.Limit.requestBytes else {
            throw DaemonAPI.tooLarge("The request")
        }
        let request = try XPCEnvelope.decode(EventBlobRequest.self, from: data)
        let run = try DaemonAPI.runID(request.runId)
        if let violation = request.violation { throw violation }
        return CheckedBlob(request: request, run: run)
    }
}
