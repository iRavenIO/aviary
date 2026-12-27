import ArgumentParser
import AviaryKit
import Foundation

/// `aviary log`: commands about the local log.
struct LogCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "log", abstract: "Work with the local log.",
        subcommands: [Reseal.self, Keys.self])

    /// `aviary log reseal`: append a new seal over every run head and the
    /// installation head with the present keys. Earlier records and seals are not changed.
    struct Reseal: ContextCommand {
        static let configuration = CommandConfiguration(
            commandName: "reseal",
            abstract: "Seal every run and the installation log again with the present keys.",
            discussion: """
                Adds a new seal over the last record of every run and of the installation \
                log. Earlier records and seals are never changed.
                """)

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            let connection: DaemonConnection
            switch await services.launcher.connect() {
            case .success(let made): connection = made
            case .failure(let failure):
                context.printError(
                    RunText.prefix + "the Aviary daemon is not available: "
                        + SafeText.clean(failure.reason, keepNewlines: false))
                return RunExit.unavailable
            }
            defer { connection.close() }
            do {
                let reply = try await connection.resealLog()
                context.print("Wrote \(reply.sealed) \(reply.sealed == 1 ? "seal" : "seals").")
                // A run that could not be sealed is named with its reason.
                for skip in reply.skipped {
                    context.printError(
                        "Not sealed: run \(SafeText.clean(skip.runId, keepNewlines: false)): "
                            + SafeText.clean(skip.reason, keepNewlines: false))
                }
                if let reason = reply.installSkipped {
                    context.printError(
                        "Not sealed: the installation log: "
                            + SafeText.clean(reason, keepNewlines: false))
                }
                return reply.skipped.isEmpty && reply.installSkipped == nil
                    ? ExitStatus.valid : ExitStatus.failure
            } catch let error as AviaryError {
                context.printError(
                    RunText.prefix + SafeText.block(error.description, indent: "  "))
                return RunExit.status(for: error)
            } catch {
                context.printError(RunText.prefix + "the log could not be sealed.")
                return ExitStatus.failure
            }
        }
    }
    /// `aviary log keys`: print the key ids of the present seal keys of this
    /// Mac, from the daemon's key store. A person compares them with the key ids an export
    /// file names.
    struct Keys: ContextCommand {
        static let configuration = CommandConfiguration(
            commandName: "keys",
            abstract: "Print the key ids of this Mac's present seal keys.",
            discussion: """
                Prints the algorithm and key id of each seal key in this Mac's Keychain. \
                Compare them with the key ids an exported log names.
                """)

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            let connection: DaemonConnection
            switch await services.launcher.connect() {
            case .success(let made): connection = made
            case .failure(let failure):
                context.printError(
                    RunText.prefix + "the Aviary daemon is not available: "
                        + SafeText.clean(failure.reason, keepNewlines: false))
                return RunExit.unavailable
            }
            defer { connection.close() }
            do {
                // Only keys whose id is their own key's are printed.
                let keys = try await connection.logKeys().trustedKeys()
                guard !keys.isEmpty else {
                    context.printError(RunText.prefix + "the daemon gave no seal keys.")
                    return ExitStatus.failure
                }
                for key in keys { context.print("\(key.algorithm.rawValue) \(key.keyId)") }
                return ExitStatus.valid
            } catch let error as AviaryError {
                context.printError(
                    RunText.prefix + SafeText.block(error.description, indent: "  "))
                return RunExit.status(for: error)
            } catch {
                context.printError(RunText.prefix + "the seal keys could not be read.")
                return ExitStatus.failure
            }
        }
    }
}

/// `aviary verify [run] [--policy pq] [--file x.jsonl]` (L5-B,
/// LR32 b): check a run's records and seals, or an export file with no daemon.
struct VerifyCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "verify",
        abstract: "Check the local log of a run, or of every run, or an export file.",
        discussion: """
            Checks each record's hash, the links between records, the seals and the \
            installation log. With a run id it checks that run; with none, every run; with \
            --file, an export file made by `aviary run export`, with no daemon. A seal must \
            carry both signatures (policy hybrid); --policy pq asks for the ML-DSA-87 \
            signature alone.

            The check reaches up to the last seal still there. Someone who can write to this \
            Mac's disk could take seals away and write new records after the last one he \
            leaves. Only an export that somebody else holds shows that. A deleted run is named \
            "deleted", never "ok" alone: nothing is known of what was in it. "deleted, not proven" \
            means that no seal reaches the entry that says so. That is normal right after a \
            deletion and for runs that the preview 0.5.4 deleted.

            For a run with an unsealed-tail or a seal that could not be made, `aviary log reseal` \
            makes a new seal. It signs the records as they are, so look at those after the last \
            seal first.

            The verdict is the last line. Names from the log or the file stand in quotes: \
            whoever wrote it chose them.

            The exit status is 0 when every run passes and 70 when a fault is found or the keys \
            of a file are the wrong ones. "deleted, not proven" ends with 65 for a file, because \
            whoever has such a log can forge it. It ends with 0 for this Mac's own log, where it \
            is a warning: a deletion made a moment ago looks the same until the next seal.

            The keys that check a run come from this Mac's Keychain. A file names its own \
            keys; the command prints their ids, and you compare them with `aviary log keys`.
            """)

    @Argument(help: ArgumentHelp("The id of the run. Default: every run.", valueName: "run"))
    var runId: String?

    @Option(
        name: .long,
        help: ArgumentHelp(
            "The seal policy: hybrid (default) or pq.", valueName: "policy"))
    var policy: String = SealPolicy.hybrid.rawValue

    @Option(
        name: .customLong("key"),
        help: ArgumentHelp(
            "With --file: the key id you expect; repeat for each. The file must name exactly "
                + "these keys.",
            valueName: "id"))
    var pinned: [String] = []

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Check this export file instead of the daemon's log. Needs no daemon.",
            valueName: "path"))
    var file: String?

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        guard let sealPolicy = SealPolicy(rawValue: policy) else {
            context.printError(RunText.prefix + "--policy is hybrid or pq.")
            return ExitStatus.usage
        }
        if let file {
            guard runId == nil else {
                context.printError(RunText.prefix + "give a run id or --file, not both.")
                return ExitStatus.usage
            }
            return await verifyFile(
                file, policy: sealPolicy, context: context, services: services)
        }
        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return RunExit.unavailable
        }
        defer { connection.close() }
        do {
            var ids: [String]
            var installFailed = false
            if let runId {
                ids = [runId]
            } else {
                let base = try await connection.exportRun(ExportRunRequest(runId: nil))
                ids = base.existingRuns
                // The installation log is checked once, whether or not there are runs.
                let whole = LogVerifier.verify(LogExportFile.input(from: base, policy: sealPolicy))
                let install = Self.installOnly(whole)
                context.printVerdict("Installation log: " + (install.isEmpty ? "ok" : "FAILED"))
                for fault in install {
                    context.printVerdict("  fault: " + LogExportFile.describe(fault))
                }
                // A deleted run is in no list of runs, so its deletion is named here.
                for warning in whole.warnings where Self.isInstall(warning) {
                    context.printVerdict("  warning: " + LogExportFile.describe(warning))
                }
                if let note = LogExportFile.restoreNote(whole) { context.print(note) }
                installFailed = !install.isEmpty
                if ids.isEmpty {
                    context.print(context.style.empty("No runs."))
                }
            }
            var faulty = 0
            for id in ids {
                let reply = try await connection.exportRun(ExportRunRequest(runId: id))
                var result = LogVerifier.verify(
                    LogExportFile.input(from: reply, policy: sealPolicy))
                // With every run, the installation log's faults are named once, above.
                if self.runId == nil {
                    result.faults = result.faults.filter { !Self.isInstall($0) }
                    result.restores = []
                }
                // Before the report, so its verdict stays the last line.
                if let note = reply.keysNote {
                    context.printError("  warning: " + SafeText.clean(note, keepNewlines: false))
                }
                let foreign = reply.untrustedKeys.map {
                    "  warning: the log names a key this Mac does not hold: " + ShownText.quoted($0)
                }
                for line in LogExportFile.cut(foreign, rest: { "  warning: and \($0) more keys" }) {
                    context.printError(line)
                }
                for line in LogExportFile.report(runId: id, result) { context.printVerdict(line) }
                if !result.passed { faulty += 1 }
            }
            let failed = installFailed || faulty > 0
            if runId == nil {
                context.printVerdict(
                    failed
                        ? "All: FAILED (runs: \(ids.count), with faults: \(faulty); "
                            + "installation log: \(installFailed ? "FAILED" : "ok"))"
                        : "All: ok (runs: \(ids.count))")
            }
            return failed ? ExitStatus.failure : ExitStatus.valid
        } catch let error as AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        } catch {
            context.printError(RunText.prefix + "the log could not be read.")
            return ExitStatus.failure
        }
    }

    /// A fault of the installation log, not of a run.
    static func isInstall(_ fault: LogFault) -> Bool {
        fault.installId != nil || fault.kind == .installLog
    }

    static func installOnly(_ result: LogVerification) -> [LogFault] {
        result.faults.filter { isInstall($0) }
    }

    private func verifyFile(
        _ path: String, policy: SealPolicy, context: CLIContext, services: RunServices
    ) async -> Int32 {
        let target = context.absolutePath(path)
        let shown = SafeText.clean(target, keepNewlines: false)
        guard let data = FileManager.default.contents(atPath: target) else {
            context.printError(RunText.prefix + "cannot read \(shown).")
            return ExitStatus.failure
        }
        let contents: LogExportFile.Contents
        do {
            contents = try LogExportFile.read(data, policy: policy)
        } catch {
            if case .notAnExport(let why) = error {
                context.printError(
                    RunText.prefix + "\(shown) is not an export file: "
                        + SafeText.clean(why, keepNewlines: false))
            }
            return ExitStatus.failure
        }
        let result = LogVerifier.verify(contents.input)
        // The file's own keys verify its seals, so the verdict is only as
        // good as the keys. They are held against this Mac's keys when the daemon answers, and
        // against the ids the person pinned with --key.
        var keyStatus = ""
        var keysWrong = false
        if !pinned.isEmpty {
            let missing = pinned.filter { !contents.keyIds.contains($0) }
            let others = contents.keyIds.filter { !pinned.contains($0) }
            if missing.isEmpty && others.isEmpty {
                keyStatus = "the keys are the ones you named"
            } else {
                keyStatus = "the keys are NOT the ones you named"
                keysWrong = true
            }
        } else if case .success(let connection) = await services.launcher.connect() {
            defer { connection.close() }
            if let mine = try? await connection.logKeys().trustedKeys().map(\.keyId) {
                let foreign = contents.keyIds.filter { !mine.contains($0) }
                if foreign.isEmpty && !contents.keyIds.isEmpty {
                    keyStatus = "the keys match this Mac"
                } else {
                    keyStatus = "the keys are NOT this Mac's"
                    keysWrong = true
                }
            }
        }
        // Whoever compares the ids by eye must know when he does not see them all.
        let partly =
            contents.keyIds.count > LogExportFile.shownEntries
            ? ", and not all of them are shown" : ""
        let okText =
            keyStatus.isEmpty
            ? "no fault, but nobody has compared the keys\(partly): they must be the sender's"
            : (keysWrong ? "seals check, but " + keyStatus : "ok, " + keyStatus)
        var notes = contents.claims
        if contents.liveAtExport {
            notes.append("  note: the run was live when it was exported (the header says so)")
        }
        notes.append("Keys in this file (compare with `aviary log keys`):")
        notes += LogExportFile.keyLines(contents.keyIds, signedBy: result.signedBy)
        for line in LogExportFile.report(
            runId: contents.input.runId, result, okText: okText, notes: notes)
        {
            context.printVerdict(line)
        }
        guard result.passed && !keysWrong else { return ExitStatus.failure }
        // A file comes from somebody else, and somebody who has such a log can forge this. A
        // program that asks only for the status must not take it for a proof.
        return result.deletionUnproven ? ExitStatus.unproven : ExitStatus.valid
    }
}
