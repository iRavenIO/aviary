import AviaryKit
import Foundation
import GRDB

// The one place that gives an event its id (M5 plan, ruling E10). Every writer of `events`
// calls `appendEvent` inside its own write transaction: the gateway sink, the run state
// machine and the writers of later waves. The hash chain is added here in wave 3.

extension GRDB.Database {
    /// Appends `event` as the next event of its run and returns it with the id it got.
    ///
    /// The id is the highest id of the run plus one, read in the caller's write transaction.
    /// Writes of one database are serial, so two writers on one run never take the same id and
    /// ids only rise. The `id` of the argument is ignored. The summary is cut to the limit of
    /// the table, so a long text can never make the insert fail. `searchContent` goes to the
    /// full-text table as a bound parameter.
    @discardableResult
    public func appendEvent(_ event: Event, searchContent: String? = nil) throws -> Event {
        let last =
            try Int.fetchOne(
                self, sql: "SELECT MAX(id) FROM events WHERE runId = ?",
                arguments: [event.runId.rawValue]) ?? 0
        var next = event
        next.id = last + 1
        next.summary = Event.truncatedSummary(event.summary)
        try insertEvent(next, searchContent: searchContent)
        return next
    }
}
