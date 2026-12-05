import AviaryKit
import Foundation

/// What the fake daemon answers to `events`, and what it was asked.
struct EventsFake {
    /// The events of each run id. A run id that is not here is unknown (`notFound`).
    var events: [String: [Event]] = [:]
    var asked: [EventsRequest] = []
}

extension FakeDaemon {
    func answerEvents(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(EventsRequest.self, from: request)
        let found = eventsFake.withLock { fake -> [Event]? in
            fake.asked.append(decoded)
            return fake.events[decoded.runId]
        }
        guard let found else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such run.")))
            return
        }
        let kinds = decoded.kinds.map(Set.init)
        let after = found.filter { event in
            event.id > decoded.afterId && (kinds?.contains(event.kind) ?? true)
        }.sorted { $0.id < $1.id }
        let page = Array(after.prefix(decoded.limit))
        let answer = EventsPage(
            events: page, lastId: page.last?.id ?? decoded.afterId,
            hasMore: after.count > page.count, state: .running)
        reply(try! XPCEnvelope.encode(answer), nil)
    }
}
