import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryWorkspace
import Foundation

// `runMemory`: the memory files of one run's project and agent,
// read from the saved agent state without writing. Only memory paths, only what the reader
// returns, capped per file and in total.

extension LiveMemory {
    func runMemory(_ run: RunID) async throws(AviaryError) -> RunMemoryReply {
        let row: (run: Run, starts: [(id: RunID, startedAt: EpochMicroseconds?)])?
        do {
            row = try await database.read { db in
                guard let found = try db.run(id: run) else { return nil }
                return (found, try db.runStarts(projectId: found.projectId, agentId: found.agentId))
            }
        } catch {
            throw AviaryError(.internal, message: "The memory could not be read.")
        }
        guard let row else { throw AviaryError(.notFound, message: "The run does not exist.") }
        guard let places = places(row.run.agentId) else { return .empty }
        var liveNote: String?
        if let live, !places.liveEntries.isEmpty, await live.isRunning(run) {
            if let answer = await liveMemory(run, places: places, live: live) { return answer }
            // A paused run or a slow guest: show the saved memory, with a note.
            liveNote = Self.liveFailedNote
        }
        var reply = try savedMemory(run, row: row, places: places)
        if let liveNote { reply.notes.append(liveNote) }
        return reply
    }

    static let liveFailedNote =
        "The memory could not be read from the running VM, so the saved memory is shown."

    private func savedMemory(
        _ run: RunID, row: (run: Run, starts: [(id: RunID, startedAt: EpochMicroseconds?)]),
        places: MemoryAgentPlaces
    ) throws(AviaryError) -> RunMemoryReply {
        guard !places.memoryPaths.isEmpty else { return .empty }
        var capped = reader
        capped.maxFileBytes = RunMemoryLimits.maxFileBytes
        let memory: AgentStateMemory?
        do {
            memory = try capped.read(
                projectID: row.run.projectId, agentID: row.run.agentId,
                persist: places.persist, memoryPaths: places.memoryPaths)
        } catch {
            return RunMemoryReply(
                files: [], source: nil, notes: ["The saved memory could not be read."])
        }
        guard let memory, !memory.files.isEmpty else { return .empty }

        var files: [RunMemoryFile] = []
        var total = 0
        var leftOut = memory.leftOut
        for file in memory.files {
            if total + file.bytes.count > RunMemoryLimits.maxTotalBytes {
                leftOut += 1
                continue
            }
            total += file.bytes.count
            files.append(
                RunMemoryFile(
                    path: file.path,
                    text: MemoryText.clean(String(decoding: file.bytes, as: UTF8.self)),
                    sizeBytes: Int64(file.sizeBytes), truncated: file.truncated))
        }
        var notes: [String] = []
        if leftOut > 0 { notes.append("\(leftOut) memory files are not shown.") }

        // The run that saved the state: the last run of this project and agent that started
        // at or before the save. No such run counts the first one as the saver.
        let saved = memory.savedAt.epochMicroseconds
        let starts = row.starts
        let saverIndex = starts.lastIndex { ($0.startedAt ?? .max) <= saved } ?? 0
        let thisIndex = starts.firstIndex { $0.id == run } ?? saverIndex
        let source = RunMemorySource(
            kind: saverIndex == thisIndex ? .thisRun : .earlierRun,
            runNumber: saverIndex + 1, runCount: max(starts.count, 1))
        return RunMemoryReply(files: files, source: source, notes: notes)
    }
}

/// What the Memory tab needs of a running run: its context files, read out of the VM.
protocol RunLiveFileReading: Sendable {
    func isRunning(_ run: RunID) async -> Bool
    func contextFiles(runId: RunID, only: Set<String>?) async throws(AviaryError)
        -> ContextFilesReply
    func readContextFile(
        runId: RunID, entry: String, index: Int
    ) async throws(AviaryError) -> ContextFileReply
}

extension RunCoordinator: RunLiveFileReading {
    func isRunning(_ run: RunID) async -> Bool { activeRuns.contains(run) }
}

extension LiveMemory {
    /// The most memory files one live read asks the VM for.
    static let maxLiveFiles = 64

    /// The memory of a running run, read out of its VM with the limits of `RunMemoryLimits`
    /// (the same path as "Files of the agent"). A failure is a note, never an error. Only Markdown files count, as for the saved memory.
    func liveMemory(
        _ run: RunID, places: MemoryAgentPlaces, live: any RunLiveFileReading
    ) async -> RunMemoryReply? {
        let listing: ContextFilesReply
        do {
            listing = try await live.contextFiles(
                runId: run, only: Set(places.liveEntries.map(\.id)))
        } catch {
            return nil
        }
        var files: [RunMemoryFile] = []
        var total = 0
        var asked = 0
        var skipped = 0
        var listCut = false
        // The files of a `memory/` folder come first, so the cap never drops them for
        // other Markdown files. Transcripts are not Markdown and never count.
        var candidates: [(entry: String, index: Int, path: String)] = []
        for entry in listing.entries where entry.status == .ok {
            guard let place = places.liveEntries.first(where: { $0.id == entry.id }) else {
                continue
            }
            if entry.files.count >= GuestLimits.contextListFiles { listCut = true }
            for (index, item) in entry.files.enumerated() {
                let path = item.name.isEmpty ? place.path : place.path + "/" + item.name
                if path.hasSuffix(".md") { candidates.append((entry.id, index, path)) }
            }
        }
        let isMemoryFolder: (String) -> Bool = { $0.contains("/memory/") }
        candidates =
            candidates.filter { isMemoryFolder($0.path) }
            + candidates.filter { !isMemoryFolder($0.path) }
        do {
            for (entryId, index, path) in candidates {
                if asked >= Self.maxLiveFiles {
                    skipped += 1
                    continue
                }
                asked += 1
                let answer: ContextFileReply
                do {
                    answer = try await live.readContextFile(
                        runId: run, entry: entryId, index: index)
                } catch {
                    skipped += 1
                    continue
                }
                var text = answer.text
                var cut = answer.truncated
                if text.utf8.count > RunMemoryLimits.maxFileBytes {
                    text = String(
                        decoding: Array(text.utf8.prefix(RunMemoryLimits.maxFileBytes)),
                        as: UTF8.self)
                    cut = true
                }
                if total + text.utf8.count > RunMemoryLimits.maxTotalBytes {
                    skipped += 1
                    continue
                }
                total += text.utf8.count
                files.append(
                    RunMemoryFile(
                        path: path, text: MemoryText.clean(text), sizeBytes: Int64(answer.size),
                        truncated: cut))
            }
        }
        files.sort { $0.path < $1.path }
        var notes: [String] = []
        if skipped > 0 { notes.append("\(skipped) memory files are not shown.") }
        if listCut { notes.append("The folder has many files; some memory may not be listed.") }
        return RunMemoryReply(files: files, source: nil, notes: notes, live: true)
    }
}
