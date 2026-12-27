import AviaryChanges
import AviaryKit
import AviaryStorage
import Foundation

/// `aviary log reseal` and `aviary log keys`.
protocol LogSealServing: Sendable {
    /// Appends a new seal over every run head and the installation head. Returns the count and
    /// the runs skipped.
    func reseal() async throws(AviaryError) -> ResealLogReply
    /// The public keys of the daemon's key store (never the database's `key-made` entries).
    func keys() async throws(AviaryError) -> LogKeysReply
    /// The inputs of the log verifier for one run; with no run, only the run ids, the keys
    /// and the installation log.
    func exportRun(_ request: ExportRunRequest) async throws(AviaryError) -> ExportRunReply
    /// Writes the installation log entry of an export.
    func noteExport(_ request: NoteExportRequest) async throws(AviaryError) -> NoteExportReply
    /// How the log stands against the marks of the newest sealed heads.
    func marks() async throws(AviaryError) -> LogMarksReply
    /// A person accepts an older log after a restore. Refused without an administrator's
    /// authorisation, which only a dialog on the Mac gives.
    func acceptRestore(_ request: AcceptRestoreRequest) async throws(AviaryError) -> LogMarksReply
}

/// The seal calls when the daemon has no seal keys.
struct UnavailableLogSeals: LogSealServing {
    func reseal() async throws(AviaryError) -> ResealLogReply {
        throw AviaryError(.invalidState, message: "The seal keys of this Mac are not available.")
    }

    func keys() async throws(AviaryError) -> LogKeysReply {
        throw AviaryError(.invalidState, message: "The seal keys of this Mac are not available.")
    }

    func exportRun(_ request: ExportRunRequest) async throws(AviaryError) -> ExportRunReply {
        throw AviaryError(.invalidState, message: "The local log is not available.")
    }

    func noteExport(_ request: NoteExportRequest) async throws(AviaryError) -> NoteExportReply {
        throw AviaryError(.invalidState, message: "The local log is not available.")
    }

    func marks() async throws(AviaryError) -> LogMarksReply {
        LogMarksReply(state: .unavailable, reason: "The local log is not available.")
    }

    func acceptRestore(_ request: AcceptRestoreRequest) async throws(AviaryError) -> LogMarksReply {
        throw AviaryError(.invalidState, message: "The local log is not available.")
    }
}

/// The seal calls over the daemon's database with the installation's keys, as they load
struct LiveLogSeals: LogSealServing {
    let database: AviaryDatabase
    let holder: SealKeyHolder
    let longWrite: LongWriteMark
    var now: @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds }
    /// Checks the authorisation of `acceptRestore`, as for the delete of a run.
    var authorization: any DeleteAuthorizationChecking = SystemDeleteAuthorization()

    init(
        database: AviaryDatabase, holder: SealKeyHolder,
        longWrite: LongWriteMark = LongWriteMark()
    ) {
        self.longWrite = longWrite
        self.database = database
        self.holder = holder
    }

    init(database: AviaryDatabase, keys: SealKeys) {
        self.init(database: database, holder: SealKeyHolder(.ready(keys)))
    }

    private func ready() throws(AviaryError) -> SealKeys {
        switch holder.current {
        case .ready(let keys): return keys
        case .pending:
            throw AviaryError(
                .invalidState, message: "The Keychain has not given the seal keys yet. Try again.")
        case .unavailable(let reason):
            throw AviaryError(
                .invalidState,
                message: "The seal keys of this Mac are not available: \(reason)")
        }
    }

    func reseal() async throws(AviaryError) -> ResealLogReply {
        let keys = try ready()
        let ts = now()
        // An older log: one answer in place of the same reason for every run.
        if let marks = keys.marks,
            let whole = try? await database.read({ try marks.refusals(in: $0) })
                .first(where: { $0.runId == nil })
        {
            throw AviaryError(
                .invalidState, message: "The log was not sealed: \(whole.reason).")
        }
        do {
            // One run per transaction.
            let result = try await longWrite.scope {
                try await Seals.resealAll(keys: keys, ts: ts, database: database)
            }
            return ResealLogReply(
                sealed: result.sealed,
                skipped: result.skipped.map { ResealSkip(runId: $0.runId, reason: $0.reason) },
                installSkipped: result.installSkipped)
        } catch {
            throw AviaryError(
                .internal, message: "The log could not be sealed: \(String(describing: error))")
        }
    }

    func keys() async throws(AviaryError) -> LogKeysReply {
        LogKeysReply(try ready().verifyingKeys)
    }

    func exportRun(_ request: ExportRunRequest) async throws(AviaryError) -> ExportRunReply {
        let trusted = holder.keys?.verifyingKeys ?? []
        var note: String?
        switch holder.current {
        case .ready: note = nil
        case .pending: note = "the Keychain has not given the seal keys yet"
        case .unavailable(let reason): note = "the seal keys are not available: \(reason)"
        }
        let at = now()
        do {
            // A fresh seal over the run's head and the install head, before the read. A
            // chain that does not check cannot be sealed; the read then shows its fault.
            if request.seal, let runId = request.runId {
                guard case .ready(let ready) = holder.current else {
                    throw AviaryError(
                        .invalidState,
                        message: "The run cannot be exported sealed: "
                            + (note ?? "the seal keys are not available."))
                }
                let refused = try? await database.write { db -> String? in
                    var refused: String?
                    do { _ = try Seals.sealRun(runId, keys: ready, ts: at, in: db) } catch {
                        if (error as? SealWriteError)?.isMarkRefusal == true {
                            refused = "\(error)"
                        }
                    }
                    _ = try? Seals.sealInstall(keys: ready, ts: at, in: db)
                    return refused
                }
                if let refused = refused ?? nil { note = refused }
            }
            return try await database.read { [note] db in
                let data = try db.runExportData(runId: request.runId)
                // Only logged keys that the key store also holds are used to verify.
                let check = try SealKeys.checkLoggedKeys(in: db, trusted: trusted)
                return ExportRunReply(
                    runId: request.runId ?? "", deviceId: data.deviceId, live: data.live,
                    now: at, records: data.records, seals: data.seals,
                    installLog: data.installLog, existingRuns: data.existingRuns,
                    keys: LogKeysReply(check.trusted), untrustedKeys: check.untrusted,
                    keysNote: note)
            }
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .internal, message: "The log could not be read: \(String(describing: error))")
        }
    }

    func noteExport(_ request: NoteExportRequest) async throws(AviaryError) -> NoteExportReply {
        let at = now()
        do {
            let entry = try await database.write { db in
                guard
                    try Bool.fetchOne(
                        db, sql: "SELECT EXISTS (SELECT 1 FROM runs WHERE id = ?)",
                        arguments: [request.runId]) == true
                else { throw AviaryError(.notFound, message: "The run does not exist.") }
                return try InstallLog.append(
                    kind: .export, runId: request.runId,
                    body: .object(["file_sha384": .string(request.fileSha384)]), ts: at, in: db)
            }
            return NoteExportReply(entryId: entry.id)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .internal, message: "The export could not be noted: \(String(describing: error))")
        }
    }
}

// MARK: The marks

extension LiveLogSeals {
    func marks() async throws(AviaryError) -> LogMarksReply {
        switch holder.current {
        case .pending:
            return LogMarksReply(
                state: .unavailable, reason: "The Keychain has not given the seal keys yet.")
        case .unavailable(let reason): return LogMarksReply(state: .unavailable, reason: reason)
        case .ready(let keys):
            guard let marks = keys.marks else {
                return LogMarksReply(state: .unavailable, reason: "The seal keys have no marks.")
            }
            do {
                let (open, first) = try await database.read { db in
                    (
                        try marks.refusals(in: db),
                        try Int64.fetchOne(
                            db, sql: "SELECT MAX(ts) FROM install_log WHERE kind = 'mark-made'")
                    )
                }
                return LogMarksReply(
                    state: open.isEmpty ? .held : .refused,
                    reason: open.first?.reason ?? marks.storeFault,
                    since: first, refused: open.map(LogMarkRefusal.init))
            } catch {
                throw AviaryError(
                    .internal, message: "The log could not be read: \(String(describing: error))")
            }
        }
    }

    func acceptRestore(_ request: AcceptRestoreRequest) async throws(AviaryError) -> LogMarksReply {
        // First, and with nothing read or changed: only the system's dialog on the Mac gives this.
        guard let form = request.authorization, form.count == ChangeService.authorizationFormLength,
            authorization.holdsRight(DeleteRunRequest.adminRight, form: form)
        else {
            throw AviaryError(
                .invalidState,
                message: "Going on from an older log needs an administrator's name and password, "
                    + "given in the Aviary app under Settings, Data.")
        }
        let keys = try ready()
        guard let marks = keys.marks else {
            throw AviaryError(.invalidState, message: "The seal keys have no marks.")
        }
        do {
            try await marks.accept(
                request.shown.map(SealMarkRefusal.init), keys: keys, ts: now(), database: database)
        } catch SealMarkAcceptError.changedSinceShown {
            throw AviaryError(
                .invalidState, message: "The log changed since it was shown. Look at it again.")
        } catch SealMarkAcceptError.nothingToAccept {
            throw AviaryError(
                .invalidState, message: "The log holds every mark. Nothing was changed.")
        } catch {
            throw AviaryError(
                .internal,
                message: "The older log was not accepted: \(String(describing: error)). "
                    + "Nothing is sealed until it is.")
        }
        // The runs that ended in the meantime. One that is not sealed here is told apart by its log.
        try? await database.sealWaiting()
        return try await self.marks()
    }
}

extension LogMarkRefusal {
    init(_ item: SealMarkRefusal) {
        self.init(
            runId: item.runId, markHead: item.mark?.head, markSeq: item.mark?.seq,
            newHead: item.now.head, newSeq: item.now.seq)
    }
}

extension SealMarkRefusal {
    init(_ item: LogMarkRefusal) {
        var mark: SealHead?
        if let head = item.markHead, let seq = item.markSeq {
            mark = SealHead(head: head, seq: seq)
        }
        self.init(
            runId: item.runId, mark: mark, now: SealHead(head: item.newHead, seq: item.newSeq))
    }
}

/// Runs a task on a queue of its own. A Keychain call can wait for a person; on the shared threads of Swift, which are
/// as few as the cores, it would hold up everything else.
final class BlockingWorkExecutor: TaskExecutor {
    private let queue: DispatchQueue

    init(label: String) { queue = DispatchQueue(label: label) }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Loads the seal keys and the marks off the daemon's start path.
enum SealKeyLoader {
    /// The time the Keychain gets before seals are reported unavailable.
    static let timeLimit: Duration = .seconds(20)

    /// Starts the load in a detached task and returns at once. When the store answers, the
    /// holder becomes `ready`, or `unavailable` with the fault. When it has not answered within
    /// `timeLimit`, the holder becomes `unavailable`; keys that arrive later still make it
    /// `ready`. Each move to `unavailable` notes it in the install log and in each live run.
    ///
    /// The holder is `ready` only with the marks, so the daemon never seals unchecked.
    /// `retry`: how long to wait before it asks a store again that refused, such as a locked
    /// Keychain; nil asks once.
    @discardableResult
    static func start(
        holder: SealKeyHolder, store: any SealKeyStore, marks: any SealMarkStore,
        database: AviaryDatabase, timeLimit: Duration = timeLimit, retry: Duration? = nil,
        log: @escaping @Sendable (String) -> Void
    ) -> Task<Void, Never> {
        let watch = Task.detached {
            do { try await Task.sleep(for: timeLimit) } catch { return }
            let reason = "the Keychain did not answer within \(timeLimit)"
            guard holder.timeOut(reason: reason) else { return }
            log(
                "The Keychain did not give the seal keys in time; "
                    + "runs are not sealed until it does.")
            await note(reason, database: database)
        }
        let executor = BlockingWorkExecutor(label: "aviary.seal-keys")
        return Task.detached(executorPreference: executor) {
            var noted = false
            while true {
                do {
                    var keys = try await SealKeys.prepare(store: store, database: database)
                    let held = try await SealMarks.load(
                        store: marks, database: database,
                        onFault: { reason in
                            log(
                                "The mark of the newest seal could not be stored. It is tried again."
                            )
                            Task { await note(reason, runs: false, database: database) }
                        })
                    keys.marks = held
                    watch.cancel()
                    holder.set(.ready(keys))
                    if let open = try? await database.read({ try held.refusals(in: $0) }).first {
                        log("The log is not sealed: \(open.reason).")
                        await note(open.reason, database: database)
                    }
                    // What this daemon wrote to ended runs while it had no keys.
                    do { try await database.sealWaiting() } catch {
                        log("Runs that ended before the seal keys came are not sealed yet.")
                    }
                    return
                } catch {
                    watch.cancel()
                    let reason =
                        error is SealMarkError
                        ? String(describing: error)
                        : "the seal keys could not be read or made (\(String(describing: error)))"
                    if !noted {
                        log("The seal keys could not be read or made; runs are not sealed.")
                        holder.set(.unavailable(reason))
                        await note(reason, database: database)
                        noted = true
                    }
                    guard let retry, (try? await Task.sleep(for: retry)) != nil else { return }
                }
            }
        }
    }

    /// `runs` false: the runs are sealed, and only the installation log gets an entry.
    private static func note(
        _ reason: String, runs: Bool = true, database: AviaryDatabase
    ) async {
        let now = Date().epochMicroseconds
        _ = try? await database.write { db in
            try Seals.noteUnavailable(runId: nil, reason: reason, ts: now, in: db)
            for run in runs ? try db.activeRuns() : [] {
                try Seals.noteUnavailable(runId: run.id.rawValue, reason: reason, ts: now, in: db)
            }
        }
    }
}
