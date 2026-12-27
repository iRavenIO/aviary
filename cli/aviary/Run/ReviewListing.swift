import AviaryKit
import Foundation

/// `aviary review` with no run, or `aviary review --list`: the finished
/// runs that have changes, newest first, as the app's Review page lists them. It reads only;
/// it applies and discards nothing.
extension ReviewCommand {
    /// The newest finished runs asked about, as the app asks (`ReviewListModel.maxRuns`).
    static let maxListedRuns = 100

    /// One row: a finished run and its newest change set.
    struct ListRow: Equatable {
        var run: RunSummary
        var files: Int
        var state: ChangeSetState
        /// The set was carried into the run that resumed this one (migration 11).
        var carried = false
    }

    /// The state as the app's Review page words it (`ReviewListState.title`).
    static func stateTitle(_ state: ChangeSetState) -> String {
        switch state {
        case .pending: "Open"
        case .partial: "Partly applied"
        case .applied: "Applied"
        case .discarded: "Discarded"
        }
    }

    static func performList(in context: CLIContext, launcher: DaemonLauncher) async -> Int32 {
        let connection: DaemonConnection
        switch await ListSupport.connect(launcher, context: context) {
        case .success(let made): connection = made
        case .failure(let failure): return failure.status
        }
        defer { connection.close() }
        let runs: [RunSummary]
        do {
            runs = try await connection.listRuns(
                RunListRequest(
                    states: [.completed, .failed, .interrupted], limit: maxListedRuns))
        } catch {
            return ListSupport.report(
                error, what: "the runs could not be listed.", context: context)
        }
        var rows: [ListRow] = []
        var failed = 0
        for run in runs where !RunState.liveStates.contains(run.state) {
            do {
                let sets = try await connection.changeSets(runId: run.id)
                let latest = sets.max { $0.changeSet.createdAt < $1.changeSet.createdAt }
                guard let latest, latest.total > 0 else { continue }
                rows.append(
                    ListRow(
                        run: run, files: latest.total, state: latest.changeSet.state,
                        carried: latest.carriedInto != nil))
            } catch {
                // One run that cannot be read must not hide the others, as on the Review page.
                failed += 1
            }
        }
        context.print(listText(ordered(rows), style: context.listStyle))
        if failed > 0 {
            context.printError(
                "aviary: could not read the changes of "
                    + (failed == 1 ? "1 run." : "\(failed) runs."))
        }
        return ExitStatus.valid
    }

    /// Newest first: by end time, else start time, then by run id so the order is stable.
    static func ordered(_ rows: [ListRow]) -> [ListRow] {
        func time(_ run: RunSummary) -> EpochMicroseconds { run.endedAt ?? run.startedAt ?? 0 }
        return rows.sorted { a, b in
            time(a.run) != time(b.run) ? time(a.run) > time(b.run) : a.run.id < b.run.id
        }
    }

    /// The table. The run id, agent and project come from the daemon and are cleaned.
    static func listText(_ rows: [ListRow], style: TerminalStyle = .plain) -> String {
        guard !rows.isEmpty else { return style.empty("No finished runs with changes.") }
        let lines = rows.map { row -> [String] in
            [
                ListSupport.cell(row.run.id, limit: 40),
                ListSupport.cell(row.run.agentId, limit: 32),
                ListSupport.cell(row.run.projectId, limit: 40), String(row.files),
                row.carried ? "Carried" : stateTitle(row.state),
            ]
        }
        return ListSupport.table(
            [["RUN", "AGENT", "PROJECT", "FILES", "STATE"]] + lines, style: style)
    }
}

extension RunState {
    /// The states of a run that has not ended.
    fileprivate static let liveStates: Set<RunState> = [.queued, .starting, .running, .paused]
}
