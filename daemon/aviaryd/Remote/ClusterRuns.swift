import AviaryKit
import CryptoKit
import Foundation

/// What a person wants of a cluster.
public struct ClusterStart: Sendable {
    public struct SignIn: Sendable {
        public var slot: String
        public var choice: String
        /// The words of the definition for this way to sign in.
        public var title: String
        /// The value that is sealed to the injector of the run. Nil: the sign-in stays on this Mac, and the line makes the calls.
        public var value: Data?
        /// The host of the run's model gateway. The value is sealed to it and goes nowhere else. Nil: the definition of the agent names
        /// the host.
        public var gateway: String?

        public init(
            slot: String, choice: String, title: String, value: Data?, gateway: String? = nil
        ) {
            self.slot = slot
            self.choice = choice
            self.title = title
            self.value = value
            self.gateway = gateway
        }
    }

    public var placeId: String
    public var agentId: String
    public var projectId = ""
    public var projectRoot: String
    public var cwd: String
    public var title: String?
    public var prompt: String?
    public var terminal = true
    public var level = "vm"
    /// The settings of the run, as one JSON object.
    public var settings = Data("{}".utf8)
    /// Variables for the program. They do not stand in the log.
    public var environment: [String: String] = [:]
    /// What the files of this Mac say about the run. It is kept here and not sent.
    public var config = Data("{}".utf8)
    public var signIn: SignIn?
    /// The public half of an SSH key that may sign, as in a file `.pub`.
    public var signWith: String?
    public var live: LiveFolder?
    /// The folder of a copy of the project that is made for this run. Nil for a run without files and for a live copy.
    public var copy: String?
    /// Is called as soon as the run has its number, before anything is sent.
    public var created: @Sendable (_ run: String) async throws -> Void = { _ in }

    public init(placeId: String, agentId: String, projectRoot: String, cwd: String) {
        self.placeId = placeId
        self.agentId = agentId
        self.projectRoot = projectRoot
        self.cwd = cwd
    }
}

/// The runs on the clusters of the person: starts them, follows their logs, and holds their lines. It goes on with each run that has
/// not ended when the daemon starts again.
public actor ClusterRuns {
    /// What changes beside the run itself and is not kept.
    public struct Live: Sendable, Equatable {
        /// Why the place does not answer now. Nil: it does.
        public var away: String?
        /// Words about the terminal, such as that the connection broke.
        public var terminal: String?
        /// Nil for a run without a line.
        public var line: Bool?
        public var folder: LiveFolderStatus?
        /// The open questions, as the API gives them.
        public var questions = Data(#"{"access_requests":[]}"#.utf8)
    }

    public nonisolated let places: ClusterPlaces
    private let store: any ClusterRunStore
    private let keys: any PlaceKeyStore
    private let launch: RemoteLaunch
    private let parts: any ClusterLineParts
    private let resources: String
    private let pause: Duration
    private let ended: @Sendable (ClusterRun) async -> Void
    private let asked: @Sendable (ClusterRun, Live) -> Void
    private let log: @Sendable (String) -> Void

    private var runs: [String: ClusterRun] = [:]
    private var live: [String: Live] = [:]
    private var sessions: [String: PlaceSession] = [:]
    private var follows: [String: Task<Void, Never>] = [:]
    private var lines: [String: Task<Void, Never>] = [:]
    private var renewals: [String: Task<Void, Never>] = [:]
    private var loaded = false

    public init(
        places: ClusterPlaces, store: any ClusterRunStore, keys: any PlaceKeyStore,
        launch: RemoteLaunch, parts: any ClusterLineParts, resources: String,
        pause: Duration = .seconds(1),
        ended: @escaping @Sendable (ClusterRun) async -> Void = { _ in },
        asked: @escaping @Sendable (ClusterRun, Live) -> Void = { _, _ in },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.places = places
        self.store = store
        self.keys = keys
        self.launch = launch
        self.parts = parts
        self.resources = resources
        self.pause = pause
        self.ended = ended
        self.asked = asked
        self.log = log
    }

    // MARK: What is there

    /// Reads the kept runs and goes on with each that has not ended.
    public func resume() async throws(AviaryError) {
        guard !loaded else { return }
        let kept = try await store.all()
        guard !loaded else { return }
        loaded = true
        for run in kept {
            runs[run.id] = run
            if !run.logComplete, run.logFault == nil {
                goOn(run.id)
            } else if run.changesTaken == false {
                Task { await ended(run) }
            }
        }
    }

    public func holds(_ id: String) -> Bool { runs[id] != nil }
    public func run(_ id: String) -> ClusterRun? { runs[id] }
    public func all() -> [ClusterRun] { runs.values.sorted { $0.id > $1.id } }
    public func now(_ id: String) -> Live { live[id] ?? Live() }

    // MARK: Start

    private struct NewLine: Encodable, Sendable {
        struct Model: Encodable, Sendable { var agent, slot, choice: String }
        var signWith: String?
        var model: Model?
        var folder: LiveFolder?

        enum CodingKeys: String, CodingKey {
            case model, folder
            case signWith = "sign_with"
        }
    }
    private struct MadeLine: Decodable { var line, kept: KeptJSON }
    private struct Use: Encodable, Sendable {
        var slot, choice: String
        var hosts: [String]?

        init(_ way: ClusterStart.SignIn) {
            slot = way.slot
            choice = way.choice
            hosts = way.gateway.map { [$0] }
        }
    }
    private struct Create: Encodable, Sendable {
        struct Request: Encodable, Sendable {
            struct Program: Encodable, Sendable {
                var kind = "agent"
                var agent: String
            }
            struct Files: Encodable, Sendable {
                var kind = "archive"
                var bytes: Int
                var digest: String
            }
            struct Text: Encodable, Sendable {
                var bytes: Int
                var digest: String
            }
            struct Inputs: Encodable, Sendable {
                var files: Files?
                var prompt, environment: Text?
            }
            struct Secret: Encodable, Sendable {
                var name = "model"
                var use: Use
            }
            var title: String?
            var program: Program
            var interaction, life, level: String
            var inputs: Inputs?
            var secrets: [Secret]?
            var settings: RawJSON
            var line: RawJSON?
        }
        var request: Request
        var key: String
    }
    private struct Created: Decodable {
        var run: RunAnswer
        var requestDigest: String

        enum CodingKeys: String, CodingKey {
            case run
            case requestDigest = "request_digest"
        }
    }
    private struct Input: Encodable, Sendable {
        var run, name: String
        var data: Data?
        var file: String?
    }
    private struct Secrets: Encodable, Sendable {
        struct One: Encodable, Sendable {
            var name = "model"
            var use: Use
            var value: Data
        }
        var run, requestDigest: String
        var secrets: [One]

        enum CodingKeys: String, CodingKey {
            case run, secrets
            case requestDigest = "request_digest"
        }
    }

    /// Makes the run and sends what it waits for. `progress` gets words for the person.
    public func start(
        _ want: ClusterStart, progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws(AviaryError) -> ClusterRun {
        let place = try await places.place(want.placeId)
        let session = session(place)
        do {
            return try await make(want, place, session, progress)
        } catch { throw Self.shown(error) }
    }

    private func make(
        _ want: ClusterStart, _ place: ClusterPlace, _ session: PlaceSession,
        _ progress: @escaping @Sendable (String) -> Void
    ) async throws -> ClusterRun {
        var line: (kept: Data, asked: Data)?
        let onMac = want.signIn.map { $0.value == nil } ?? false
        if want.live != nil || want.signWith != nil || onMac {
            let maker = PlaceSession(
                place: place, places: places, launch: launch,
                folder: want.live.map { .init(project: $0.dir, state: $0.state) })
            do {
                let made = try JSONDecoder().decode(
                    MadeLine.self,
                    from: try await maker.request(
                        "new-line",
                        NewLine(
                            signWith: want.signWith,
                            model: onMac
                                ? want.signIn.map {
                                    .init(agent: want.agentId, slot: $0.slot, choice: $0.choice)
                                } : nil, folder: want.live)))
                line = (made.kept.data, made.line.data)
            } catch {
                await maker.close()
                throw error
            }
            await maker.close()
        }

        let helper = try await session.helper()
        var inputs = Create.Request.Inputs()
        var texts: [(name: String, data: Data)] = []
        // The nonce keeps the digest, which stands in the log, from telling a text that can be guessed.
        var nonce: String {
            SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
        }
        if let text = want.prompt {
            let data = try JSONEncoder().encode(["nonce": nonce, "text": text])
            inputs.prompt = .init(bytes: data.count, digest: Self.digest(data))
            texts.append(("prompt", data))
        }
        if !want.environment.isEmpty {
            struct Variables: Encodable {
                var nonce: String
                var variables: [String: String]
            }
            let data = try JSONEncoder().encode(
                Variables(nonce: nonce, variables: want.environment))
            inputs.environment = .init(bytes: data.count, digest: Self.digest(data))
            texts.append(("environment", data))
        }
        let archive = "files-\(UUID().uuidString.lowercased()).tar.gz"
        let archivePath = URL(fileURLWithPath: helper.folder).appendingPathComponent(archive)
        defer { try? FileManager.default.removeItem(at: archivePath) }
        if let copy = want.copy {
            progress("Packing the project")
            inputs.files = try await pack(copy, place, to: archivePath, progress)
        }
        let request = Create.Request(
            title: want.title, program: .init(agent: want.agentId),
            interaction: want.terminal ? "terminal" : "none",
            life: want.terminal ? "session" : "task", level: want.level,
            inputs: inputs.files == nil && texts.isEmpty ? nil : inputs,
            secrets: want.signIn.map { [.init(use: .init($0))] },
            settings: RawJSON(want.settings), line: line.map { RawJSON($0.asked) })

        progress("Asking \(place.name) for the run")
        let created = try JSONDecoder().decode(
            Created.self,
            from: try await helper.connection.request(
                "create", Create(request: request, key: UUID().uuidString)))
        guard RunID(rawValue: created.run.id) != nil, runs[created.run.id] == nil else {
            throw AviaryError(
                .internal, message: "The place answered with a run that cannot be new.")
        }
        var run = ClusterRun(
            id: created.run.id, placeId: place.id, placeName: place.name, agentId: want.agentId,
            projectRoot: want.projectRoot, cwd: want.cwd, title: want.title,
            askedLevel: want.level, createdAt: Date().epochMicroseconds,
            requestDigest: created.requestDigest, terminal: want.terminal)
        created.run.into(&run)
        run.folder = want.live
        run.signIn = want.signIn?.title
        run.channels =
            (want.signWith == nil ? [] : ["sign"]) + (onMac ? ["model"] : [])
            + (want.live == nil ? [] : ["files"])
        run.settings = want.settings
        run.projectId = want.projectId
        run.config = want.config
        run.changesTaken = want.copy == nil ? nil : false
        do {
            if let line { try keys.write(Self.account(run.id), line.kept) }
            try await keep(run)
            try await want.created(run.id)
            goOn(run.id)
            for (name, data) in texts {
                _ = try await helper.connection.request(
                    "input", Input(run: run.id, name: name, data: data))
            }
            if inputs.files != nil {
                progress("Sending the project to \(place.name)")
                _ = try await helper.connection.request(
                    "input", Input(run: run.id, name: "files", file: archive),
                    timeout: .seconds(3600))
            }
            if let signIn = want.signIn, let value = signIn.value {
                progress("Sealing the sign-in for this run")
                _ = try await helper.connection.request(
                    "secrets",
                    Secrets(
                        run: run.id, requestDigest: run.requestDigest,
                        secrets: [
                            .init(use: .init(signIn), value: value)
                        ]))
            }
        } catch {
            // A run that gets not all that it waits for would wait until its time is over.
            try? await stop(run.id)
            throw error
        }
        return runs[run.id] ?? run
    }

    private struct InCopy: Encodable, Sendable { var dir, file: String }
    private struct Packed: Decodable {
        var bytes: Int
        var digest: String
        var left: [String: String]?
    }

    /// A helper of its own reads the copy. The one that holds the connection never gets a folder of this Mac.
    private func pack(
        _ copy: String, _ place: ClusterPlace, to: URL, _ progress: @Sendable (String) -> Void
    ) async throws -> Create.Request.Files {
        try await inCopy(copy, place) { helper in
            let name = "files.tar.gz"
            let data = try await helper.connection.request(
                "pack", InCopy(dir: copy, file: name), timeout: .seconds(3600))
            let packed = try JSONDecoder().decode(Packed.self, from: data)
            try FileManager.default.moveItem(
                at: URL(fileURLWithPath: helper.folder).appendingPathComponent(name), to: to)
            for (path, why) in (packed.left ?? [:]).sorted(by: { $0.key < $1.key }).prefix(20) {
                progress("Not in the run: \(ShownText.quoted(path)), since \(why)")
            }
            return .init(bytes: packed.bytes, digest: packed.digest)
        }
    }

    private func inCopy<T: Sendable>(
        _ copy: String, _ place: ClusterPlace,
        _ body: @Sendable (RemoteLaunch.Started) async throws -> T
    ) async throws -> T {
        let session = PlaceSession(
            place: place, places: places, launch: launch, folder: .init(project: copy, state: copy))
        do {
            let result = try await body(try await session.helper())
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    // MARK: A run that is there

    private struct OneRun: Encodable, Sendable { var run: String }

    public func stop(_ id: String) async throws(AviaryError) {
        try await change(id, "stop", OneRun(run: id))
    }

    /// Joins the terminal of the run with the other end of a new socket pair, and gives that end.
    public func attach(_ id: String) async throws(AviaryError) -> FileHandle {
        let run = try found(id)
        guard run.terminal else {
            throw AviaryError(.invalidState, message: "The run \(id) has no terminal.")
        }
        guard run.runState == .running else {
            throw AviaryError(
                .invalidState,
                message: "The run \(id) is not Running. Only a Running run can be attached.")
        }
        let helper: RemoteLaunch.Started
        do { helper = try await session(of: run).helper() } catch { throw Self.shown(error) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "The terminal could not be opened.")
        }
        for fd in pair { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let terminal = ClusterTerminal(fd: pair[0], run: id, connection: helper.connection) {
            words in
            Task { await self.terminal(id, words) }
        }
        Task { await terminal.serve() }
        return FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    }

    private struct Change: Encodable, Sendable {
        var run: String
        var settings: RawJSON
    }

    /// Changes rules of a running run. `settings` is one JSON object, each key with its whole new value.
    public func change(_ id: String, settings: Data) async throws(AviaryError) -> Data {
        let answer = try await change(
            id, "change-settings", Change(run: id, settings: RawJSON(settings)))
        if var run = runs[id],
            case .object(let new)? = try? JSONDecoder().decode(RecordJSON.self, from: settings),
            case .object(var all)? = try? JSONDecoder().decode(RecordJSON.self, from: run.settings)
        {
            all.merge(new) { $1 }
            run.settings = (try? JSONEncoder().encode(RecordJSON.object(all))) ?? run.settings
            try await keep(run)
        }
        return answer
    }

    private struct Control: Encodable, Sendable { var run, control, value: String }

    @discardableResult
    public func control(_ id: String, _ control: String, _ value: String) async throws(AviaryError)
        -> Data
    { try await change(id, "control", Control(run: id, control: control, value: value)) }

    private struct AnswerAccess: Encodable, Sendable { var run, request, answer: String }

    public func answer(_ id: String, request: String, answer: AccessAnswer)
        async throws(AviaryError)
    {
        try await change(
            id, "answer-access", AnswerAccess(run: id, request: request, answer: answer.rawValue))
        await questions(id)
    }

    private struct Choose: Encodable, Sendable {
        var folder: LiveFolder
        var take: String
        var paths: [String]
    }

    /// Says which side of a live copy is right: `mac` or `run`. Without a path it is about all that waits.
    public func choose(_ id: String, take: String, paths: [String]) async throws(AviaryError) {
        let folder = try folder(of: id)
        _ = try await inFolder(
            id, folder, "choose", Choose(folder: folder, take: take, paths: paths))
    }

    private struct Undo: Encodable, Sendable { var folder: LiveFolder }
    private struct Undone: Decodable { var kept: [String] }

    /// Gives the folder back what it had before the run changed it. What the person changed later stays, and is named.
    public func undoFolder(_ id: String) async throws(AviaryError) -> [String] {
        let folder = try folder(of: id)
        guard try found(id).isEnded, lines[id] == nil else {
            throw AviaryError(
                .invalidState,
                message: "Stop the run first. Its live copy still works on this folder.")
        }
        let data = try await inFolder(id, folder, "undo-folder", Undo(folder: folder))
        return (try? JSONDecoder().decode(Undone.self, from: data))?.kept ?? []
    }

    private func folder(of id: String) throws(AviaryError) -> LiveFolder {
        guard let folder = try found(id).folder else {
            throw AviaryError(.invalidState, message: "The run \(id) has no live copy of a folder.")
        }
        return folder
    }

    private func inFolder(
        _ id: String, _ folder: LiveFolder, _ type: String, _ body: some Encodable & Sendable
    ) async throws(AviaryError) -> Data {
        let place = try await places.place(try found(id).placeId)
        let session = PlaceSession(
            place: place, places: places, launch: launch,
            folder: .init(project: folder.dir, state: folder.state))
        do {
            let data = try await session.request(type, body)
            await session.close()
            return data
        } catch {
            await session.close()
            throw Self.shown(error)
        }
    }

    private struct Fetch: Encodable, Sendable {
        var run, part, file: String
        var bytes: Int
        var digest: String
    }
    private struct Result: Decodable {
        struct Part: Decodable {
            var part: String
            var bytes: Int
            var digest: String
        }
        var parts: [Part]?
    }

    /// Brings the changed files of an ended run into `copy`, the copy of the project that it began with. False: the run changed
    /// nothing. After an error the copy is good for nothing.
    public func takeChanges(_ id: String, into copy: String) async throws(AviaryError) -> Bool {
        let run = try found(id)
        do {
            let helper = try await session(of: run).helper()
            let result = try JSONDecoder().decode(
                Result.self, from: try await helper.connection.request("result", OneRun(run: id)))
            guard let part = result.parts?.first(where: { $0.part == "changes" }) else {
                return false
            }
            let name = "changes-\(UUID().uuidString.lowercased()).tar.gz"
            let path = URL(fileURLWithPath: helper.folder).appendingPathComponent(name)
            defer { try? FileManager.default.removeItem(at: path) }
            _ = try await helper.connection.request(
                "fetch",
                Fetch(run: id, part: part.part, file: name, bytes: part.bytes, digest: part.digest),
                timeout: .seconds(3600))
            try await inCopy(copy, try await places.place(run.placeId)) { helper in
                try FileManager.default.moveItem(
                    at: path, to: URL(fileURLWithPath: helper.folder).appendingPathComponent(name))
                _ = try await helper.connection.request(
                    "take-changes", InCopy(dir: copy, file: name), timeout: .seconds(3600))
            }
            return true
        } catch { throw Self.shown(error) }
    }

    /// The changed files are here, or never will be.
    public func changesAreTaken(_ id: String) async throws(AviaryError) {
        var run = try found(id)
        run.changesTaken = true
        try await keep(run)
    }

    public func label(_ id: String, title: String??, pinned: Bool?) async throws(AviaryError) {
        var run = try found(id)
        if let title { run.title = title }
        if let pinned { run.pinned = pinned }
        try await keep(run)
    }

    /// Takes an ended run off this Mac. The place keeps what it has of it.
    public func forget(_ id: String) async throws(AviaryError) {
        guard try found(id).isEnded else {
            throw AviaryError(.invalidState, message: "The run \(id) has not ended. Stop it first.")
        }
        follows.removeValue(forKey: id)?.cancel()
        lines.removeValue(forKey: id)?.cancel()
        renewals.removeValue(forKey: id)?.cancel()
        try await store.remove(id)
        runs[id] = nil
        live[id] = nil
        try? keys.delete(Self.account(id))
    }

    /// Takes a place off this Mac. One with a run that has not ended stays.
    public func removePlace(_ id: String) async throws(AviaryError) {
        guard !runs.values.contains(where: { $0.placeId == id && !$0.isEnded }) else {
            throw AviaryError(
                .invalidState, message: "A run at this place has not ended. Stop it first.")
        }
        try await places.remove(id)
        await sessions.removeValue(forKey: id)?.close()
    }

    /// Ends every helper. The runs go on.
    public func close() async {
        let tasks = Array(follows.values) + Array(lines.values) + Array(renewals.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        follows = [:]
        renewals = [:]
        lines = [:]
        for session in sessions.values { await session.close() }
        sessions = [:]
    }

    // MARK: Following

    private struct Follow: Encodable, Sendable {
        var run: String
        var after: Int
        var head: String?
    }
    private struct Event: Decodable {
        var number: Int
        var kind: String
        var data: Data
        var record: Int?
        var verified: Int?
    }
    private struct Waiting: Decodable { var message: String }
    private struct TakenEvent: Encodable { var event: Int }

    private func goOn(_ id: String) {
        guard follows[id] == nil else { return }
        follows[id] = Task { await follow(id) }
        if runs[id]?.isEnded == false { renewals[id] = Task { await renew(id) } }
        guard let run = runs[id], !run.isEnded, !run.channels.isEmpty, lines[id] == nil else {
            return
        }
        live[id, default: Live()].line = false
        lines[id] = Task { await hold(run) }
    }

    /// The access to a run of a cluster that is reached directly holds for a day.
    private func renew(_ id: String) async {
        while !Task.isCancelled, let run = runs[id] {
            if let place = try? await places.place(run.placeId), place.api != nil {
                _ = try? await session(place).request("renew", OneRun(run: id))
            }
            try? await Task.sleep(for: .seconds(6 * 3600))
        }
    }

    private func follow(_ id: String) async {
        var wait = pause
        while !Task.isCancelled, let run = runs[id] {
            do {
                let (last, head) = try await store.last(run: id)
                let helper = try await session(of: run).helper()
                await refresh(id)
                try await read(id, helper.connection, after: last, head: head)
                await refresh(id)
                set(id) { $0.away = nil }
                if var run = runs[id], run.isEnded {
                    run.logComplete = true
                    try? await keep(run)
                    lines.removeValue(forKey: id)?.cancel()
                    renewals.removeValue(forKey: id)?.cancel()
                    if run.changesTaken == false { Task { await ended(run) } }
                    return
                }
            } catch let error as RemoteError where error.code == "log_not_good" {
                log("The log of run \(id) is not good.")
                if var run = runs[id] {
                    run.logFault = error.message
                    try? await keep(run)
                }
                return
            } catch {
                if Task.isCancelled { return }
                set(id) { $0.away = Self.shown(error).message }
            }
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, .seconds(60))
        }
    }

    /// Reads the log until the run has ended or the connection is over.
    private func read(_ id: String, _ connection: RemoteConnection, after: Int, head: String?)
        async throws
    {
        let events = AsyncStream<RemoteMessage>.makeStream()
        let request = Number()
        async let answer = connection.request(
            "follow", Follow(run: id, after: after, head: head), events: events.continuation,
            timeout: nil, started: { request.set($0) })
        var fault: (any Error)?
        for await message in events.stream {
            defer { connection.took(message, id: request.value) }
            guard fault == nil else { continue }
            if message.type == "waiting" {
                let words = try? JSONDecoder().decode(Waiting.self, from: message.body)
                set(id) { $0.away = words?.message ?? "The place does not answer." }
                continue
            }
            guard message.type == "event",
                let event = try? JSONDecoder().decode(Event.self, from: message.body)
            else { continue }
            set(id) { $0.away = nil }
            do {
                try await take(id, event)
                try connection.tell("taken", id: request.value, TakenEvent(event: event.number))
            } catch {
                fault = error
                try? connection.tell("cancel", id: request.value, Nothing())
            }
        }
        do { _ = try await answer } catch { throw fault ?? error }
    }

    private func take(_ id: String, _ event: Event) async throws {
        switch event.kind {
        case "record":
            guard let number = event.record else { return }
            try await store.append(run: id, number: number, record: event.data)
            // A question comes and goes with a record of its own.
            if event.data.range(of: Data(#""note":"access-request""#.utf8)) != nil {
                await questions(id)
            }
        case "seal":
            guard let verified = event.verified, var run = runs[id], verified > run.verified else {
                return
            }
            run.verified = verified
            try await keep(run)
        case "state": await refresh(id)
        default: break
        }
    }

    private func refresh(_ id: String) async {
        guard let run = runs[id],
            let data = try? await session(of: run).request("get", OneRun(run: id)),
            let answer = try? JSONDecoder().decode(RunAnswer.self, from: data), var now = runs[id]
        else { return }
        answer.into(&now)
        if now != runs[id] { try? await keep(now) }
        await questions(id)
    }

    private func questions(_ id: String) async {
        guard let run = runs[id] else { return }
        guard run.runState == .running else { return set(id) { $0.questions = Live().questions } }
        if let data = try? await session(of: run).request("access-requests", OneRun(run: id)) {
            set(id) { $0.questions = data }
            asked(run, now(id))
        }
    }

    // MARK: The line

    private func hold(_ run: ClusterRun) async {
        let id = run.id
        var wait = pause
        while !Task.isCancelled, runs[id]?.isEnded == false {
            var session: PlaceSession?
            do {
                guard let kept = try keys.read(Self.account(id)) else {
                    set(id) {
                        $0.away = "The key of the line to this Mac is gone from the Keychain."
                    }
                    return
                }
                let place = try await places.place(run.placeId)
                let own = PlaceSession(
                    place: place, places: places, launch: launch,
                    folder: run.folder.map { .init(project: $0.dir, state: $0.state) },
                    resources: run.channels.contains("model"))
                session = own
                let line = ClusterLine(
                    hold: ClusterLineHold(kept: kept, run: run, resources: resources), parts: parts,
                    stands: { up in Task { await self.line(id, up) } },
                    folder: { status in Task { await self.folder(id, status) } })
                try await line.serve(try await own.helper().connection)
            } catch {
                if !Task.isCancelled {
                    log("The line of run \(id) broke: \(Self.shown(error).message)")
                }
            }
            await session?.close()
            if Task.isCancelled { break }
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, .seconds(30))
        }
        set(id) { $0.line = false }
    }

    private func line(_ id: String, _ up: Bool) { set(id) { $0.line = up } }
    private func folder(_ id: String, _ status: LiveFolderStatus) { set(id) { $0.folder = status } }
    private func terminal(_ id: String, _ words: String?) { set(id) { $0.terminal = words } }

    // MARK: Small things

    private func set(_ id: String, _ change: (inout Live) -> Void) {
        guard runs[id] != nil else { return }
        change(&live[id, default: Live()])
    }

    private func found(_ id: String) throws(AviaryError) -> ClusterRun {
        guard let run = runs[id] else {
            throw AviaryError(.notFound, message: "There is no run \(id) at a place of this Mac.")
        }
        return run
    }

    private func keep(_ run: ClusterRun) async throws(AviaryError) {
        runs[run.id] = run
        try await store.save(run)
    }

    private func session(_ place: ClusterPlace) -> PlaceSession {
        if let session = sessions[place.id] { return session }
        let session = PlaceSession(place: place, places: places, launch: launch)
        sessions[place.id] = session
        return session
    }

    private func session(of run: ClusterRun) async throws(AviaryError) -> PlaceSession {
        session(try await places.place(run.placeId))
    }

    @discardableResult
    private func change(_ id: String, _ type: String, _ body: some Encodable & Sendable)
        async throws(AviaryError) -> Data
    {
        let run = try found(id)
        do { return try await session(of: run).request(type, body) } catch {
            throw Self.shown(error)
        }
    }

    private static func account(_ run: String) -> String { "line_" + run }

    /// The error for a person. What a place says is cut and has no control characters.
    static func shown(_ error: any Error) -> AviaryError {
        if let error = error as? AviaryError { return error }
        guard let error = error as? RemoteError else {
            return AviaryError(.internal, message: "The place could not be used.")
        }
        let text = String(
            String.UnicodeScalarView(
                error.message.unicodeScalars.prefix(1000).map {
                    [.control, .format, .lineSeparator, .paragraphSeparator].contains(
                        $0.properties.generalCategory) ? " " : $0
                }))
        return AviaryError(
            error.code == "run_not_found" ? .notFound : .invalidState,
            message: "The place says: \(text)")
    }

    static func digest(_ data: Data) -> String {
        "sha384:" + SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The number of a request, which is known when it went out.
private final class Number: @unchecked Sendable {
    private let lock = NSLock()
    private var number: UInt64 = 0
    var value: UInt64 { lock.withLock { number } }
    func set(_ new: UInt64) { lock.withLock { number = new } }
}

/// A member of an answer that is kept as it came.
struct KeptJSON: Decodable, Sendable {
    let data: Data
    init(from decoder: any Decoder) throws {
        data = try JSONEncoder().encode(RawJSON.Value(from: decoder))
    }
}
