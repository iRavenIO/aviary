import AviaryKit
import Foundation

/// What the fake daemon answers to `events`, and what it was asked.
struct EventsFake {
    /// The events of each run id. A run id that is not here is unknown (`notFound`).
    var events: [String: [Event]] = [:]
    var asked: [EventsRequest] = []
    /// The run state each page reports.
    var runState: RunState = .running
    /// What `signInWays` answers, the error it answers with when set, and what it was asked.
    var signInWaysReply = SignInWaysReply(ways: [])
    var signInWaysError: AviaryError?
    var signInWaysAsked: [SignInWaysRequest] = []
    /// What a `signInWays` request with `link` answers, when set, and the error it answers with
    /// when set; else the two above.
    var signInLinkReply: SignInWaysReply?
    var signInLinkError: AviaryError?
    /// What `contextFiles` and `readContextFile` answer, per entry id and number for a file, the
    /// error each answers with when set, and what they were asked.
    var contextListing = ContextFilesReply(entries: [])
    var contextFileReplies: [String: ContextFileReply] = [:]
    var contextFilesError: AviaryError?
    var contextFilesAsked: [ContextFilesRequest] = []
    var contextFileAsked: [ContextFileRequest] = []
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
            hasMore: after.count > page.count,
            state: eventsFake.withLock { $0.runState })
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerSignInWays(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(SignInWaysRequest.self, from: request)
        let (answer, error) = eventsFake.withLock { fake -> (SignInWaysReply, AviaryError?) in
            fake.signInWaysAsked.append(decoded)
            if decoded.link != nil {
                return (
                    fake.signInLinkReply ?? fake.signInWaysReply,
                    fake.signInLinkError ?? fake.signInWaysError
                )
            }
            return (fake.signInWaysReply, fake.signInWaysError)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerContextFiles(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContextFilesRequest.self, from: request)
        let (answer, error) = eventsFake.withLock { fake -> (ContextFilesReply, AviaryError?) in
            fake.contextFilesAsked.append(decoded)
            return (fake.contextListing, fake.contextFilesError)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerReadContextFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContextFileRequest.self, from: request)
        let (answer, error) = eventsFake.withLock { fake -> (ContextFileReply?, AviaryError?) in
            fake.contextFileAsked.append(decoded)
            return (
                fake.contextFileReplies["\(decoded.entry)/\(decoded.index)"],
                fake.contextFilesError
            )
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        guard let answer else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such entry.")))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }
}
