import AviaryKit
import Foundation

@testable import aviary

/// What the fake daemon's `allEvents` serves: `items` newest first, in pages; the cursor is the
/// index of the next item. It filters by kind as the daemon does and records each request.
struct AllEventsFake {
    var items: [AllEventsItem] = []
    var totals: [AgentTotals] = []
    var asked: [AllEventsRequest] = []
    /// When set, every call fails with it.
    var error: AviaryError?
}

extension FakeDaemon {
    func answerAllEvents(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(AllEventsRequest.self, from: request)
        let (items, totals, error) = allEventsFake.withLock { fake in
            fake.asked.append(decoded)
            return (fake.items, fake.totals, fake.error)
        }
        if let error = error ?? decoded.violation {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        let kinds = decoded.effectiveKinds.map(Set.init)
        let matching = items.filter { kinds?.contains($0.event.kind) ?? true }
        let start = decoded.cursor.flatMap(Int.init) ?? 0
        let end = min(matching.count, start + decoded.limit)
        let page = AllEventsPage(
            items: Array(matching[min(start, end)..<end]),
            nextCursor: end < matching.count ? String(end) : nil,
            totals: decoded.totals && decoded.cursor == nil ? totals : nil)
        reply(try! XPCEnvelope.encode(page), nil)
    }
}
