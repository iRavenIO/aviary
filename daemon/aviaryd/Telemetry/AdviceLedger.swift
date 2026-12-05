import AviaryKit
import Darwin
import Foundation

/// The local record of advice (amendment C45, plan `context-plan.md` section 10 F): one record
/// per suggestion per run, and the count of `advisor` steps of each run. One file per run,
/// `<folder>/<run id>.json`, in the daemon's own state folder. Nothing leaves the Mac; the
/// export is text the client saves.
///
/// The ledger also holds the bounds of a client's report: only `shown`, `accepted` and
/// `dismissed`; one stored `shown` per suggestion per run and one choice (a repeat is
/// ignored); a choice only after `shown`; at most `maxStepsPerRun` steps per run.
///
/// Each run's work is serialised (review H1): a report holds the run from its first check to
/// its save, across the event write, and `forget` waits for it. The state in memory is the
/// source of truth for the cap (review L1), so a save that keeps failing cannot let the steps
/// grow. A run once forgotten takes no more steps and gets no file again (review M3).
public actor AdviceLedger {
    /// The most `advisor` steps one run may hold.
    public static let maxStepsPerRun = 200

    /// What the ledger keeps for one run.
    struct RunFile: Codable, Equatable {
        var steps: Int
        var records: [AdviceRecord]
    }

    private let folder: URL
    /// The runs read or changed since the daemon started; the cap counts from here.
    private var files: [RunID: RunFile] = [:]
    /// The runs whose records were removed. A run id is never used again.
    private var forgotten: Set<RunID> = []
    /// The runs one call holds now, and the calls waiting for each, in order.
    private var busy: Set<RunID> = []
    private var waiters: [RunID: [CheckedContinuation<Void, Never>]] = [:]

    /// `folder` is made on the first write, readable by the owner only.
    public init(folder: URL) {
        self.folder = folder
    }

    /// Checks a step a client reports and, when it is allowed, calls `write` with the
    /// `advisor` step and then stores the record. Returns false for a repeat `shown` or a
    /// second choice, which are accepted and ignored (no event, no count).
    ///
    /// - Parameters:
    ///   - suggestion: the rules' suggestion with this id for the run now, or nil when the rules
    ///     do not give it. A `shown` needs it: the record's numbers are the daemon's own.
    ///   - write: writes the `advisor` event; when it throws, nothing is stored or counted.
    public func report(
        run: RunID, suggestionId: SuggestionID, domain: AdviceDomain, result: AdviceResult,
        suggestion: ContextSuggestion?, at time: EpochMicroseconds,
        write: @Sendable (AdvisorStep) async throws(AviaryError) -> Void
    ) async throws(AviaryError) -> Bool {
        guard AdviceResult.fromClient.contains(result) else {
            throw Self.refused("a client may report only shown, accepted or dismissed")
        }
        guard suggestionId.domain == domain else {
            throw Self.refused("the suggestion is not of that domain")
        }
        // Amendment C47: `passedActMark` names the daemon's own act, never a client's step.
        guard !suggestionId.isDaemonAct else {
            throw Self.refused("the daemon alone records its act at the act mark")
        }
        await acquire(run)
        defer { release(run) }
        guard !forgotten.contains(run) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        var file = try current(run)
        let index = file.records.firstIndex { $0.suggestionId == suggestionId }
        if result == .shown, index != nil { return false }
        if result != .shown, let index, file.records[index].choice != nil { return false }
        guard file.steps < Self.maxStepsPerRun else {
            throw AviaryError(
                .invalidState,
                message: "The run already holds \(Self.maxStepsPerRun) advice steps; no more are "
                    + "recorded.")
        }
        switch (result, index) {
        case (.shown, _):
            guard let suggestion, suggestion.id == suggestionId else {
                throw Self.refused("the rules do not give this suggestion for the run now")
            }
            file.records.append(
                AdviceRecord(runId: run.rawValue, suggestion: suggestion, shownAt: time))
        case (_, let index?):
            file.records[index].choice = result
            file.records[index].choiceAt = time
        case (_, nil):
            throw Self.refused("the suggestion was not shown in this run")
        }
        file.steps += 1
        try await write(AdvisorStep(domain: domain, suggestionId: suggestionId, result: result))
        // `forget` waits for this call, so the run cannot have been forgotten meanwhile; the
        // check stays for safety.
        guard !forgotten.contains(run) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        files[run] = file
        try save(file, run)
        return true
    }

    /// Amendment C47: the daemon's own act at the act mark. Under the run's hold, it runs `act`
    /// only while the run is known and holds fewer than `maxStepsPerRun` steps, then calls
    /// `write` with the `advisor` step (`passedActMark`, provider `rules`, the act's result)
    /// and stores a record of it. Returns the result, or nil when `act` did not run. A result
    /// other than `applied` or `fellBack` is stored as `fellBack`. The suggestion id is fixed
    /// here: no caller names it, and `report` still refuses it from a client.
    public func recordAct(
        run: RunID, signals: [AdviceSignal], at time: EpochMicroseconds,
        recordFellBack: Bool = true,
        act: @Sendable () async -> AdviceResult,
        write: @Sendable (AdvisorStep) async throws(AviaryError) -> Void
    ) async -> AdviceResult? {
        await acquire(run)
        defer { release(run) }
        guard !forgotten.contains(run), var file = try? current(run),
            file.steps < Self.maxStepsPerRun
        else { return nil }
        var result = await act()
        if result != .applied { result = .fellBack }
        // Review N6: a crossing's later held-back tries are not recorded and do not count.
        if result == .fellBack, !recordFellBack { return result }
        let step = AdvisorStep(domain: .context, suggestionId: .passedActMark, result: result)
        // The act happened: it counts toward the cap even when its event cannot be written.
        file.steps += 1
        if (try? await write(step)) != nil {
            file.records.append(
                AdviceRecord(
                    runId: run.rawValue, suggestionId: .passedActMark, domain: .context,
                    signals: signals, choice: result, shownAt: time, choiceAt: time))
        }
        guard !forgotten.contains(run) else { return result }
        files[run] = file
        try? save(file, run)
        return result
    }

    /// The records of `run`, in the order they were shown; empty when it has none.
    public func records(_ run: RunID) async throws(AviaryError) -> [AdviceRecord] {
        await acquire(run)
        defer { release(run) }
        guard !forgotten.contains(run) else { return [] }
        return try current(run).records
    }

    /// Adds the run's outcome to each record that has none yet.
    public func setOutcome(_ run: RunID, _ outcome: AdviceOutcome) async throws(AviaryError) {
        await acquire(run)
        defer { release(run) }
        guard !forgotten.contains(run) else { return }
        var file = try current(run)
        guard file.records.contains(where: { $0.outcome == nil }) else { return }
        for index in file.records.indices where file.records[index].outcome == nil {
            file.records[index].outcome = outcome
        }
        files[run] = file
        try save(file, run)
    }

    /// The runs that have a file, sorted.
    public func runs() -> [RunID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return RunID(rawValue: String(name.dropLast(5)))
        }
    }

    /// Removes the records of `run`, as its other data goes when it is deleted. It waits for
    /// a report in progress on the run, and the run takes no step afterwards.
    public func forget(_ run: RunID) async throws(AviaryError) {
        await acquire(run)
        defer { release(run) }
        forgotten.insert(run)
        files[run] = nil
        let url = fileURL(run)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw AviaryError(.internal, message: "The run's advice records could not be removed.")
        }
    }

    /// `records` as JSON lines: one record per line, keys sorted, each line ended by a newline.
    public static func jsonLines(_ records: [AdviceRecord]) throws(AviaryError) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var out = ""
        for record in records {
            guard let data = try? encoder.encode(record),
                let line = String(data: data, encoding: .utf8)
            else { throw AviaryError(.internal, message: "An advice record could not be written.") }
            out += line + "\n"
        }
        return out
    }

    // MARK: One call per run

    private func acquire(_ run: RunID) async {
        guard busy.contains(run) else {
            busy.insert(run)
            return
        }
        await withCheckedContinuation { waiters[run, default: []].append($0) }
        // The run was handed over by `release`; it stays in `busy`.
    }

    private func release(_ run: RunID) {
        if var queue = waiters[run], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[run] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busy.remove(run)
        }
    }

    // MARK: Files

    private func fileURL(_ run: RunID) -> URL {
        folder.appendingPathComponent(run.rawValue + ".json", isDirectory: false)
    }

    /// The run's state in memory, read from its file the first time.
    private func current(_ run: RunID) throws(AviaryError) -> RunFile {
        if let file = files[run] { return file }
        let file = try load(run)
        files[run] = file
        return file
    }

    private func load(_ run: RunID) throws(AviaryError) -> RunFile {
        let url = fileURL(run)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return RunFile(steps: 0, records: [])
        }
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(RunFile.self, from: data),
            file.records.allSatisfy({ $0.runId == run.rawValue })
        else {
            throw AviaryError(.internal, message: "The run's advice records could not be read.")
        }
        return file
    }

    /// Writes the file through a new temporary file made with mode 0600, then renames it, so
    /// the records are never readable by others (review L3). The folder is set to 0700 each
    /// time.
    private func save(_ file: RunFile, _ run: RunID) throws(AviaryError) {
        let failed = AviaryError(.internal, message: "The run's advice records could not be saved.")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(file) else { throw failed }
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: folder.path)
        } catch {
            throw failed
        }
        let temporary = folder.appendingPathComponent(
            ".\(run.rawValue).\(UUID().uuidString).tmp", isDirectory: false)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw failed }
        let written = data.withUnsafeBytes { bytes -> Bool in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard written, synced, rename(temporary.path, fileURL(run).path) == 0 else {
            unlink(temporary.path)
            throw failed
        }
    }

    private static func refused(_ why: String) -> AviaryError {
        AviaryError(.invalidState, message: "The advice step was refused: \(why).")
    }
}
