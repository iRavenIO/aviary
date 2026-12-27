import ArgumentParser
import AviaryKit
import Foundation

extension RunCommand {
    /// `aviary run export <run> -o file.jsonl [--format ...] [--force]` (L5-B,
    /// LR32 b): write a run's records as a JSON Lines file that
    /// `aviary verify --file` checks with no daemon.
    struct Export: ContextCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Write a run's local log to a new file.",
            discussion: """
                Checks the run first and refuses a run with a fault; --force writes it anyway \
                and puts the faults in the file's header. The file holds the header, the \
                records as stored, the public keys, the run's seals and its installation log \
                entries; `aviary verify --file` checks it with no daemon. --format otel or \
                ocsf writes one projection row per record instead, as JSON lines. An existing \
                file is never replaced. The command prints the key ids the file names; compare \
                them with `aviary log keys`. Each export is noted in the installation log.
                """)

        /// What the file holds.
        enum Format: String, ExpressibleByArgument, CaseIterable {
            case canonical
            case otel
            case ocsf
        }

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Option(
            name: [.customShort("o"), .long],
            help: ArgumentHelp("The new file to write.", valueName: "path"))
        var output: String

        @Option(
            name: .long,
            help: ArgumentHelp(
                "canonical (default, verifiable), otel or ocsf.", valueName: "format"))
        var format: Format = .canonical

        @Flag(
            name: .long,
            help: ArgumentHelp("Write a run that has a fault; the header names the faults."))
        var force = false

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
                let reply = try await connection.exportRun(
                    ExportRunRequest(runId: runId, seal: true))
                let result = LogVerifier.verify(LogExportFile.input(from: reply, policy: .hybrid))
                // A live run is exported only with --force.
                if reply.live && !force {
                    context.printError(
                        RunText.prefix + "the run is still live; its file would end before its "
                            + "end marker. Stop the run, or use --force to write it as it is now.")
                    return ExitStatus.failure
                }
                if !result.passed && !force {
                    for line in LogExportFile.report(runId: runId, result) { context.print(line) }
                    context.printError(
                        RunText.prefix + "the run has faults; nothing was written. "
                            + "--force writes it with the faults in its header.")
                    return ExitStatus.failure
                }
                let data = try content(reply, result)
                let target = context.absolutePath(output)
                let shown = SafeText.clean(target, keepNewlines: false)
                switch ContextExport.write(data, to: target) {
                case .success: break
                case .failure(let problem):
                    context.printError(RunText.prefix + "cannot write \(shown): \(problem.text)")
                    return ExitStatus.failure
                }
                let digest = LogExportFile.sha384(data)
                let note: NoteExportReply
                do {
                    note = try await connection.noteExport(
                        NoteExportRequest(runId: runId, fileSha384: digest))
                } catch {
                    context.printError(
                        RunText.prefix + "the file \(shown) was written, but the export could "
                            + "not be noted in the installation log.")
                    throw error
                }
                context.print(
                    "Exported \(LogExportFile.recordCount(reply.records.count)) of run "
                        + "\(SafeText.clean(runId, keepNewlines: false)) to \(shown)")
                context.print("File SHA-384: \(digest) (installation log entry \(note.entryId))")
                context.print("Key ids in this file (compare with `aviary log keys`):")
                for key in reply.keys.trustedKeys() { context.print("  " + key.keyId) }
                if reply.keys.trustedKeys().isEmpty { context.print("  none") }
                if !result.passed {
                    context.printNote(
                        RunText.prefix + "written with \(result.faults.count) fault(s), named in "
                            + "the file's header.")
                }
                return ExitStatus.valid
            } catch let error as AviaryError {
                context.printError(
                    RunText.prefix + SafeText.block(error.description, indent: "  "))
                return RunExit.status(for: error)
            } catch let error as LogExportFile.Failure {
                if case .notAnExport(let why) = error {
                    context.printError(RunText.prefix + why + "; nothing was written.")
                }
                return ExitStatus.failure
            } catch {
                context.printError(RunText.prefix + "the run could not be exported.")
                return ExitStatus.failure
            }
        }

        private func content(_ reply: ExportRunReply, _ result: LogVerification) throws -> Data {
            let lines = try LogExportFile.lines(
                reply: reply, verification: result,
                verifiedAt: Date(timeIntervalSince1970: Double(reply.now) / 1_000_000),
                placeholders: force)
            guard format != .canonical else { return LogExportFile.file(lines) }
            // The projections read the same stored bytes: the lines after the header.
            let records = Array(lines.dropFirst().prefix(reply.records.count))
            guard let kind = ExportProjections.Format(rawValue: format.rawValue) else {
                throw LogExportFile.Failure.notAnExport("unknown format")
            }
            do {
                return LogExportFile.file(
                    try ExportProjections.rows(
                        records: records, format: kind, deviceId: reply.deviceId,
                        runId: reply.runId
                    ).map { Data($0.utf8) })
            } catch {
                throw LogExportFile.Failure.notAnExport("a record cannot be projected")
            }
        }
    }
}
