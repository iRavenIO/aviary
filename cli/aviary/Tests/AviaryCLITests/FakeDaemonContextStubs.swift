import AviaryKit
import Foundation

/// What the fake daemon answers to `events`, and what it was asked.
struct EventsFake {
    /// The events of each run id. A run id that is not here is unknown (`notFound`).
    var events: [String: [Event]] = [:]
    var asked: [EventsRequest] = []
    /// The run state each page reports.
    var runState: RunState = .running
    /// The `reportAdviceStep` requests, and the error each answers with when set.
    var reported: [ReportAdviceStepRequest] = []
    var reportError: AviaryError?
    /// The JSON lines of each run id for `adviceRecords`; a run id not here is unknown.
    var records: [String: String] = [:]
    var recordsAsked: [AdviceRecordsRequest] = []
    /// What `typeContextCommand` answers, the error it answers with when set, and what it was
    /// asked.
    var typeReply = TypeContextCommandReply(typed: true)
    var typeError: AviaryError?
    var typeAsked: [TypeContextCommandRequest] = []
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
    /// What `rankAdvice` answers (nil: an error), and what `rankAdvice` and `undoAdvice` were
    /// asked. `undoReplies` are used in turn; the last one repeats.
    var rankReply: RankAdviceReply?
    var rankAsked: [RankAdviceRequest] = []
    var undoReplies: [UndoAdviceReply] = [UndoAdviceReply(undone: true)]
    var undoError: AviaryError?
    var undoAsked: [UndoAdviceRequest] = []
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

    func answerReportAdviceStep(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ReportAdviceStepRequest.self, from: request)
        let error = eventsFake.withLock { fake -> AviaryError? in
            fake.reported.append(decoded)
            return fake.reportError
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        reply(try! XPCEnvelope.encode(ReportAdviceStepReply(recorded: true)), nil)
    }

    func answerAdviceRecords(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(AdviceRecordsRequest.self, from: request)
        let found = eventsFake.withLock { fake -> String? in
            fake.recordsAsked.append(decoded)
            return decoded.runId.flatMap { fake.records[$0] }
        }
        guard let found else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such run.")))
            return
        }
        reply(try! XPCEnvelope.encode(AdviceRecordsReply(jsonLines: found)), nil)
    }

    func answerTypeContextCommand(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(TypeContextCommandRequest.self, from: request)
        let (answer, error) = eventsFake.withLock {
            fake -> (TypeContextCommandReply, AviaryError?) in
            fake.typeAsked.append(decoded)
            return (fake.typeReply, fake.typeError)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerRankAdvice(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(RankAdviceRequest.self, from: request)
        let answer = eventsFake.withLock { fake -> RankAdviceReply? in
            fake.rankAsked.append(decoded)
            return fake.rankReply
        }
        guard let answer else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.internal, message: "No rank.")))
            return
        }
        reply(try! XPCEnvelope.encode(answer), nil)
    }

    func answerUndoAdvice(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(UndoAdviceRequest.self, from: request)
        let (answer, error) = eventsFake.withLock { fake -> (UndoAdviceReply, AviaryError?) in
            fake.undoAsked.append(decoded)
            let next =
                fake.undoReplies.count > 1 ? fake.undoReplies.removeFirst() : fake.undoReplies[0]
            return (next, fake.undoError)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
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
