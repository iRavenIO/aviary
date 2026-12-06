import AviaryKit
import Darwin
import Foundation

/// What the fake daemon answers to the golden image calls, and what it was asked.
struct GoldenFake {
    var images: [CustomImageSummary] = []
    var listed: [ListCustomImagesRequest] = []
    var started: [StartImageSessionRequest] = []
    var startError: AviaryError?
    /// The session id `startImageSession` gives.
    var sessionId = BuildID(rawValue: "build_01J00000000000000000000009")!
    /// The answers of `imageSessionStatus`, one per call; the last one stays. Empty: ready.
    var statuses: [ImageSessionStatusReply] = []
    var statusCalls = 0
    /// The sizes `openImageSessionShell` was asked for, and its error.
    var shells: [(rows: Int, columns: Int)] = []
    var shellError: AviaryError?
    /// The answers of `createCustomImage`, one per call; the last one stays.
    var creates: [CreateCustomImageReply] = []
    var createError: AviaryError?
    var createRequests: [CreateCustomImageRequest] = []
    var cancelled: [String] = []
    var renamed: [RenameCustomImageTagRequest] = []
    var deleted: [String] = []
    var choices: [SetCustomImageChoiceRequest] = []
    /// The error rename, delete and choice answer with, when set.
    var changeError: AviaryError?
}

extension FakeDaemon {
    func answerListCustomImages(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ListCustomImagesRequest.self, from: request)
        let images = golden.withLock { fake -> [CustomImageSummary] in
            fake.listed.append(decoded)
            return fake.images
        }
        reply(try! XPCEnvelope.encode(images), nil)
    }

    func answerStartImageSession(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(StartImageSessionRequest.self, from: request)
        let (error, id) = golden.withLock { fake -> (AviaryError?, BuildID) in
            fake.started.append(decoded)
            return (fake.startError, fake.sessionId)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        reply(try! XPCEnvelope.encode(ImageSessionStarted(sessionId: id, state: .starting)), nil)
    }

    func answerImageSessionStatus(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let status = golden.withLock { fake -> ImageSessionStatusReply in
            fake.statusCalls += 1
            guard let first = fake.statuses.first else {
                return ImageSessionStatusReply(state: .ready)
            }
            if fake.statuses.count > 1 { fake.statuses.removeFirst() }
            return first
        }
        reply(try! XPCEnvelope.encode(status), nil)
    }

    func answerOpenImageSessionShell(
        rows: Int, columns: Int, reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        let error = golden.withLock { fake -> AviaryError? in
            fake.shells.append((rows, columns))
            return fake.shellError
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let daemonEnd = fds[1]
        let script = state.withLock { $0.script }
        DispatchQueue.global().async { script(daemonEnd) }
        reply(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func answerCreateCustomImage(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(CreateCustomImageRequest.self, from: request)
        let (answer, error) = golden.withLock {
            fake -> (CreateCustomImageReply?, AviaryError?) in
            fake.createRequests.append(decoded)
            let first = fake.creates.first
            if fake.creates.count > 1 { fake.creates.removeFirst() }
            return (first, fake.createError)
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
        } else {
            reply(try! XPCEnvelope.encode(answer ?? CreateCustomImageReply()), nil)
        }
    }

    func answerCancelImageSession(
        sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        golden.withLock { $0.cancelled.append(sessionId) }
        reply(try! XPCEnvelope.encode(CustomImageDone()), nil)
    }

    func answerRenameCustomImageTag(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(RenameCustomImageTagRequest.self, from: request)
        let error = golden.withLock { fake -> AviaryError? in
            fake.renamed.append(decoded)
            return fake.changeError
        }
        done(error, reply)
    }

    func answerDeleteCustomImage(
        imageId: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let error = golden.withLock { fake -> AviaryError? in
            fake.deleted.append(imageId)
            return fake.changeError
        }
        done(error, reply)
    }

    func answerSetCustomImageChoice(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(SetCustomImageChoiceRequest.self, from: request)
        let error = golden.withLock { fake -> AviaryError? in
            fake.choices.append(decoded)
            return fake.changeError
        }
        done(error, reply)
    }

    private func done(_ error: AviaryError?, _ reply: @Sendable (Data?, Data?) -> Void) {
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
        } else {
            reply(try! XPCEnvelope.encode(CustomImageDone()), nil)
        }
    }
}
