import AviaryKit
import Foundation
import Observation

/// The three groups of the file list, plus the collapsed group of ignored files.
public enum ReviewGroup: String, Sendable, CaseIterable {
    case attention
    case conflicts
    case changes
    case ignored

    public var title: String {
        switch self {
        case .attention: "Needs attention"
        case .conflicts: "Conflicts"
        case .changes: "Changes"
        case .ignored: "Ignored by .gitignore"
        }
    }
}

/// What the window says after an apply, an Undo or a resume. Plain text, made from the daemon's
/// `ApplyResult`.
public struct ReviewOutcome: Equatable, Sendable {
    public enum Kind: Sendable, Equatable { case applied, rolledBack, undone, undoPending }

    public var kind: Kind
    public var headline: String
    public var details: [String]
    /// For a rollback: the row that stopped the apply, with its reason.
    public var stoppedRow: String?
    /// Paths Aviary left alone because someone else changed them.
    public var kept: [String]
    /// An apply that left a ticked file out (it failed, was refused, or needs a choice), or an Undo
    /// that left the agent's version in a file.
    public var unfinished = false
}

/// The state and the actions of the Review window for one run. It holds no view
/// code. File names come from the guest: the model keeps them as text and the views show them as
/// text.
@MainActor @Observable
public final class ReviewModel {
    public let runId: String
    /// The run's project, named in the headline of an apply. Nil when not known.
    public var projectName: String?

    // MARK: State

    public private(set) var summary: ChangeSetSummary?
    public private(set) var rows: [ChangeRow] = [] {
        didSet {
            rowIndex = Dictionary(
                rows.enumerated().map { ($1.change.path, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }
    @ObservationIgnored private var rowIndex: [String: Int] = [:]
    /// Paths that are ticked.
    public private(set) var selection: Set<String> = []
    /// The row whose diff is on the right.
    public private(set) var selectedPath: String?
    public private(set) var diff: FileDiffReply?
    public private(set) var diffError: String?
    /// Paths whose diff was shown. A protected file can be ticked only after that.
    public private(set) var shownDiffs: Set<String> = []
    /// Rows the last apply reported as `conflict`; they await a choice.
    public private(set) var conflictPaths: Set<String> = []
    public private(set) var resolutions: [String: ChangeResolution] = [:]
    public private(set) var result: ApplyResult?
    public private(set) var isLoaded = false
    public private(set) var isBusy = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "ReviewModel") }
    }
    /// Paths the person marked "Viewed". Kept for the model's life only. It is
    /// a reading aid: it has no effect on the selection or on what Apply sends.
    public private(set) var viewed: Set<String> = []

    @ObservationIgnored private let client: any ChangesClient
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var diffToken = 0
    /// Called after a call that may have changed the change status, so the Runs list can ask
    /// again.
    @ObservationIgnored public var didChange: (@MainActor () -> Void)?

    public init(
        runId: String, client: any ChangesClient, timeZone: TimeZone = .current,
        projectName: String? = nil
    ) {
        self.runId = runId
        self.projectName = projectName
        self.client = client
        self.timeZone = timeZone
    }

    // MARK: Loading

    /// Reads the run's change set and all its rows, and ticks the default rows.
    public func load() async { await load(keepsChoices: false) }

    /// With `keepsChoices` the list is read again under the eyes of the person: what they unticked
    /// stays so, and a file that changed is neither viewed nor shown any more.
    private func load(keepsChoices: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let sets = try await client.changeSets(runId: runId)
            // One change set per run in v1; the newest one wins if there are more.
            summary = sets.max { $0.changeSet.createdAt < $1.changeSet.createdAt }
            let before = rows
            try await loadRows()
            let defaults = Set(rows.filter(Self.isTickedByDefault).map(\.change.path))
            selection = keepsChoices ? choices(before: before, defaults: defaults) : defaults
            isLoaded = true
            errorText = nil
        } catch {
            errorText = Self.describe(error)
            isLoaded = true
        }
    }

    /// The ticks after a list was read again, with the marks of changed files taken back.
    private func choices(before: [ChangeRow], defaults: Set<String>) -> Set<String> {
        let old = Dictionary(before.map { ($0.change.path, $0.change) }) { first, _ in first }
        let same = Set(
            rows.map(\.change).filter { new in
                guard let was = old[new.path], was.kind == new.kind, was.mode == new.mode else {
                    return false
                }
                return was.agentHash == new.agentHash
                    && (new.agentHash != nil || new.kind == .deleted)
            }.map(\.path))
        viewed.formIntersection(same)
        shownDiffs.formIntersection(same)
        let unticked = Set(before.filter(Self.isTickedByDefault).map(\.change.path))
            .subtracting(selection)
        return defaults.subtracting(unticked).union(selection.intersection(same))
    }

    private func loadRows() async throws {
        guard let summary else {
            rows = []
            return
        }
        var all: [ChangeRow] = []
        var after: String?
        // The page count is bounded so a daemon that never ends the list cannot hold the window.
        for _ in 0..<200 {
            let page = try await client.changeSet(
                ChangeSetRequest(
                    runId: runId, changeSetId: summary.changeSet.id, after: after,
                    limit: ChangeSetRequest.maxLimit))
            self.summary = page.summary
            all += page.rows
            guard let next = page.nextAfter else { break }
            after = next
        }
        rows = all
        // The cached diffs belong to the rows read before.
        diffs = [:]
        diffErrors = [:]
        diffEpoch += 1
    }

    // MARK: Rows

    public static func isPending(_ row: ChangeRow) -> Bool {
        row.change.decision == .pending || row.change.decision == .held
    }

    /// A row that can be ticked at all: it waits for a decision and is not `notAppliable`.
    public static func isSelectable(_ row: ChangeRow) -> Bool {
        isPending(row) && !row.change.flags.contains(.notAppliable)
    }

    /// Protected rows and ignored rows start unticked.
    public static func isTickedByDefault(_ row: ChangeRow) -> Bool {
        isSelectable(row) && !row.change.flags.contains(.protected)
            && !row.change.flags.contains(.ignored)
    }

    public func row(_ path: String) -> ChangeRow? { rowIndex[path].map { rows[$0] } }

    public func group(of row: ChangeRow) -> ReviewGroup {
        let flags = row.change.flags
        if conflictPaths.contains(row.change.path) { return .conflicts }
        if flags.contains(.ignored) && !flags.contains(.protected) { return .ignored }
        if !flags.subtracting([.ignored]).isEmpty { return .attention }
        return .changes
    }

    /// The non-empty groups in window order. Rows that were decided already stay visible, in
    /// their group, so the list still shows what the apply did.
    public var groups: [(group: ReviewGroup, rows: [ChangeRow])] {
        ReviewGroup.allCases.compactMap { group in
            let inGroup = shownRows.filter { self.group(of: $0) == group }
            return inGroup.isEmpty ? nil : (group, inGroup)
        }
    }

    /// Limits the list to some paths (the files a tool call of the selected range touched). It
    /// limits what is shown, never what Apply and Discard act on.
    public var pathFilter: ((String) -> Bool)?
    /// The same, by row: the time a file was first seen changed, when the row carries it.
    public var rowFilter: ((ChangeRow) -> Bool)?

    var shownRows: [ChangeRow] {
        guard pathFilter != nil || rowFilter != nil else { return rows }
        return rows.filter { isShown($0) }
    }

    private func isShown(_ row: ChangeRow) -> Bool {
        (pathFilter?(row.change.path) ?? true) && (rowFilter?(row) ?? true)
    }

    /// A sentence for a limited list, or nil. Ticked files that are hidden are still applied, so
    /// the sentence says so.
    public var filterNote: String? {
        guard pathFilter != nil || rowFilter != nil else { return nil }
        let hiddenTicked = rows.filter { row in
            selection.contains(row.change.path) && !isShown(row)
        }.count
        var text =
            "Showing \(shownRows.count) of \(rows.count) files: those that changed in the selected time."
        if hiddenTicked > 0 {
            text +=
                " \(hiddenTicked) ticked \(hiddenTicked == 1 ? "file is" : "files are") hidden and still counted by Apply."
        }
        return text
    }

    public var attentionCount: Int {
        rows.filter { Self.isPending($0) && group(of: $0) == .attention }.count
    }

    public var conflictCount: Int {
        rows.filter { Self.isPending($0) && conflictPaths.contains($0.change.path) }.count
    }

    // MARK: Selection

    public func isTicked(_ path: String) -> Bool { selection.contains(path) }

    /// Whether the box of a row can be ticked now: the row is selectable, and a protected row
    /// needs its diff shown first. Unticking is always possible.
    public func canTick(_ path: String) -> Bool {
        guard let row = row(path), Self.isSelectable(row) else { return false }
        if row.change.flags.contains(.protected) { return shownDiffs.contains(path) }
        return true
    }

    /// Ticks or unticks a row. Returns whether the selection changed.
    @discardableResult
    public func toggle(_ path: String) -> Bool {
        if selection.contains(path) {
            selection.remove(path)
            return true
        }
        guard canTick(path) else { return false }
        selection.insert(path)
        return true
    }

    // MARK: Diff

    /// Makes a row the selected one and loads its diff. A diff that arrives after another row
    /// was chosen is dropped.
    public func show(_ path: String) async {
        guard row(path) != nil else { return }
        selectedPath = path
        diff = nil
        diffError = nil
        diffToken += 1
        let token = diffToken
        do {
            // The live change set of a running run is checkpoint 0; a final one is checkpoint 1.
            let reply = try await client.fileDiff(
                FileDiffRequest(
                    runId: runId, path: path,
                    checkpoint: isLive ? ChangeSet.liveCheckpointN : 1))
            guard token == diffToken else { return }
            diff = reply
            shownDiffs.insert(path)
        } catch {
            guard token == diffToken else { return }
            diffError = Self.describe(error)
        }
    }

    // MARK: File tree, ticks by folder, all diffs in one column

    /// The text of the filter field above the tree. It limits what the tree and the diff column
    /// show. It never changes a tick: a hidden file keeps its tick, and Apply still sends it.
    public var filterQuery = ""
    /// Ids of the folder lines the person folded.
    public private(set) var collapsedFolders: Set<String> = []
    /// Paths of the files whose diff section the person folded.
    public private(set) var collapsedFiles: Set<String> = []
    /// The diffs read so far for the column, by path.
    public private(set) var diffs: [String: FileDiffReply] = [:]
    public private(set) var diffErrors: [String: String] = [:]
    /// Rises when the rows are read again, so a section that is on screen asks for its diff again.
    public private(set) var diffEpoch = 0
    /// Rises when the person picks a file in the tree, so the column scrolls to `selectedPath`.
    public private(set) var scrollTick = 0
    @ObservationIgnored private var loadingDiffs: Set<String> = []

    /// The rows the tree and the column show: the shown rows that match the filter field.
    public var treeRows: [ChangeRow] {
        let query = filterQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return shownRows }
        return shownRows.filter { $0.displayPath.localizedCaseInsensitiveContains(query) }
    }

    /// Every line of the tree for `treeRows`, folded or not.
    public var allTreeEntries: [ReviewTreeEntry] { ReviewFileTree.entries(treeRows) }

    /// The lines of the tree to draw: those inside a folded folder are left out. While the
    /// filter field has text every folder is open, so a match is never hidden.
    public var treeEntries: [ReviewTreeEntry] {
        let entries = allTreeEntries
        guard filterQuery.trimmingCharacters(in: .whitespaces).isEmpty,
            !collapsedFolders.isEmpty
        else { return entries }
        var out: [ReviewTreeEntry] = []
        var hiddenBelow: Int?
        for entry in entries {
            if let depth = hiddenBelow {
                if entry.depth > depth { continue }
                hiddenBelow = nil
            }
            out.append(entry)
            if entry.kind == .folder, collapsedFolders.contains(entry.id) {
                hiddenBelow = entry.depth
            }
        }
        return out
    }

    /// The rows of the column, in the order of the tree.
    public var columnRows: [ChangeRow] {
        allTreeEntries.compactMap { $0.path.flatMap { row($0) } }
    }

    public func toggleFolderFold(_ id: String) {
        if !collapsedFolders.insert(id).inserted { collapsedFolders.remove(id) }
    }

    public func toggleFileFold(_ path: String) {
        if !collapsedFiles.insert(path).inserted { collapsedFiles.remove(path) }
    }

    /// Picks a file in the tree: opens its section and scrolls the column to it.
    public func reveal(_ path: String) {
        guard row(path) != nil else { return }
        selectedPath = path
        collapsedFiles.remove(path)
        scrollTick += 1
    }

    /// The paths below a folder that a folder tick acts on: files that can be ticked now, and
    /// files that are ticked. A protected file whose diff was never shown is left out, and so is a file that is decided already or that Aviary never applies.
    public func tickablePaths(below paths: [String]) -> [String] {
        paths.filter { canTick($0) || isTicked($0) }
    }

    /// The box of a folder: all, none or some of its tickable files are ticked. Nil when it has
    /// no file to tick.
    public func folderState(below paths: [String]) -> ReviewTickState? {
        let tickable = tickablePaths(below: paths)
        guard !tickable.isEmpty else { return nil }
        let ticked = tickable.filter { selection.contains($0) }.count
        if ticked == 0 { return .off }
        return ticked == tickable.count ? .on : .mixed
    }

    /// A click on a folder's box: all ticked becomes none; none or some becomes all.
    public func toggleFolder(below paths: [String]) {
        guard let state = folderState(below: paths) else { return }
        let tickable = tickablePaths(below: paths)
        if state == .on {
            selection.subtract(tickable)
        } else {
            selection.formUnion(tickable)
        }
    }

    /// Reads the diff of one file for the column, once. A failure is kept for that file only.
    public func loadDiff(_ path: String) async {
        guard row(path) != nil, diffs[path] == nil, !loadingDiffs.contains(path) else { return }
        loadingDiffs.insert(path)
        defer { loadingDiffs.remove(path) }
        let epoch = diffEpoch
        do {
            let reply = try await client.fileDiff(
                FileDiffRequest(
                    runId: runId, path: path,
                    checkpoint: isLive ? ChangeSet.liveCheckpointN : 1))
            guard epoch == diffEpoch else { return }
            diffs[path] = reply
            diffErrors[path] = nil
            shownDiffs.insert(path)
        } catch {
            guard epoch == diffEpoch else { return }
            diffErrors[path] = Self.describe(error)
        }
    }

    // MARK: Conflicts

    /// The choices offered for a conflicting row. Keep both is not offered for a deletion: the
    /// agent's version is absent. Whether the project's file is absent is not known
    /// to the window; the daemon refuses that case in the result.
    public func resolutionChoices(for path: String) -> [ChangeResolution] {
        guard let row = row(path), conflictPaths.contains(path) else { return [] }
        return row.change.kind == .deleted
            ? [.keepMine, .takeAgents] : [.keepMine, .takeAgents, .keepBoth]
    }

    public func resolve(_ path: String, as choice: ChangeResolution?) {
        guard conflictPaths.contains(path) else { return }
        if let choice, resolutionChoices(for: path).contains(choice) {
            resolutions[path] = choice
        } else if choice == nil {
            resolutions[path] = nil
        }
    }

    /// Ticked conflicting rows that have no choice yet. Apply stays off while there are any.
    public var unresolvedConflicts: [String] {
        selection.filter { conflictPaths.contains($0) && resolutions[$0] == nil }.sorted()
    }

    // MARK: Apply

    public var interrupted: InterruptedApply? { summary?.interrupted.first }

    /// The change set is the live one of a running run. It can be applied at the end of a
    /// turn, never discarded.
    public var isLive: Bool { summary?.changeSet.isLive == true }

    /// The turn whose end the live change set is as of; the Changes tab sets it from the trace.
    /// The daemon's own number wins when it sends one.
    public var liveTurn: Int?

    /// The daemon says the live set can be applied now, at the end of a turn,
    /// and the run's trace shows no turn that began since.
    public var isApplicableLive: Bool {
        isLive && summary?.applicableLive == true && !agentWorking
    }

    /// The run's trace shows a turn that has not ended (`LiveChanges.isWorking`).
    public var agentWorking = false

    @ObservationIgnored private var followedEnded: Int?
    @ObservationIgnored private var followedMarker: Int64?

    /// Follows the run's trace while a live set is shown, so Apply turns on at a
    /// turn end and off when the next turn begins, with no reopening. The set is read again
    /// when a turn ended or the daemon stored a new listing since the last call; the first call
    /// only takes note.
    public func follow(endedTurns: [Int], liveMarker: Int64?, working: Bool) async {
        agentWorking = working
        if let turn = endedTurns.max() { liveTurn = turn }
        let first = followedEnded == nil
        let changed = followedEnded != endedTurns.count || followedMarker != liveMarker
        followedEnded = endedTurns.count
        followedMarker = liveMarker
        guard !first, changed, isLive, !isBusy else { return }
        await load(keepsChoices: true)
        if let turn = endedTurns.max() { liveTurn = turn }
    }

    /// Why Apply is off for a live change set while the agent works.
    public static let liveApplyReason =
        "The agent is working. Apply is possible when this turn ends."

    /// The line over a live change set, or nil for any other. Why it cannot be applied now is
    /// beside the disabled Apply (`applyBlockedReason`).
    public var liveNote: String? {
        guard isLive else { return nil }
        let when = (summary?.liveTurn ?? liveTurn).map { " (turn \($0))" } ?? ""
        return "Changes so far\(when)."
    }

    /// The reason under the disabled Apply of a live change set the agent is still working
    /// on; nil for any other.
    public var applyBlockedReason: String? {
        if isCarried { return ChangeSetSummary.carriedText }
        return isLive && !isApplicableLive ? Self.liveApplyReason : nil
    }

    /// The set's run was resumed and its undecided changes went on in the new run: it is shown
    /// and never applied, discarded or undone here.
    public var isCarried: Bool { summary?.carriedInto != nil }

    /// "Carried into the resumed run", for the banner of a carried set.
    public var carriedNote: String? { isCarried ? ChangeSetSummary.carriedText : nil }

    /// "Turn 2" for a file whose first change was seen in a turn the daemon named.
    public static func turnText(_ row: ChangeRow) -> String? {
        row.firstSeenTurn.map { "Turn \($0)" }
    }

    public var canApply: Bool {
        guard !isLive || isApplicableLive, !isBusy, !isCarried, interrupted == nil, let summary
        else {
            return false
        }
        let state = summary.changeSet.state
        return !selection.isEmpty && unresolvedConflicts.isEmpty
            && (state == .pending || state == .partial)
    }

    public var applyTitle: String {
        selection.count == 1 ? "Apply 1 file" : "Apply \(selection.count) files"
    }

    /// The main button of the merge request view: "Approve and apply 3 files". Nil when no
    /// row is left to decide, so the window shows no button that would apply nothing.
    public var approveTitle: String? {
        guard hasPending else { return nil }
        return "Approve and apply "
            + (selection.count == 1 ? "1 file" : "\(selection.count) files")
    }

    /// Whether a row of the set is still undecided (pending or held).
    public var hasPending: Bool {
        rows.contains { $0.change.decision == .pending || $0.change.decision == .held }
    }

    /// Whether the last reply applied the change set in full: the apply finished and the set
    /// is `applied`. A part apply (`partial`) is not.
    public var isFullyApplied: Bool {
        guard let result, result.status == .applied, !result.undoPending else { return false }
        return summary?.changeSet.state == .applied
    }

    /// The notice the window hands to the main window after a full apply, else nil.
    public var appliedNotice: AppliedNotice? {
        guard isFullyApplied, let result else { return nil }
        return AppliedNotice(
            runId: runId, project: projectName, count: Self.appliedCount(result),
            applyId: summary?.undoableApplyId ?? result.applyId)
    }

    private static func appliedCount(_ result: ApplyResult) -> Int {
        result.rows.filter { $0.outcome == .applied || $0.outcome == .alreadyEqual }.count
    }

    // MARK: Viewed

    public func isViewed(_ path: String) -> Bool { viewed.contains(path) }

    /// Marks a row viewed or not. A path that is not a row of the set is ignored. Showing a
    /// file does not mark it.
    public func setViewed(_ path: String, _ isViewed: Bool) {
        guard row(path) != nil else { return }
        if isViewed { viewed.insert(path) } else { viewed.remove(path) }
    }

    /// The rows marked viewed.
    public var viewedCount: Int { rows.filter { viewed.contains($0.change.path) }.count }

    /// "2 of 5 viewed".
    public var viewedText: String { "\(viewedCount) of \(rows.count) viewed" }

    /// The file tree of some rows, for the list at the left.
    public func fileTree(_ rows: [ChangeRow]) -> [ReviewTreeEntry] { ReviewFileTree.entries(rows) }

    /// The request `apply` sends: the ticked paths in path order, and the choices for the ticked
    /// conflicting rows.
    public func applyRequest() -> ApplyChangesRequest? {
        guard let summary else { return nil }
        let chosen = selection.sorted()
        var choices: [String: ChangeResolution] = [:]
        for path in chosen where conflictPaths.contains(path) {
            if let choice = resolutions[path] { choices[path] = choice }
        }
        // A live set names the turn it was listed at; the daemon refuses it
        // when a newer turn began.
        return ApplyChangesRequest(
            runId: runId, changeSetId: summary.changeSet.id, selections: chosen,
            resolutions: choices, liveTurn: isLive ? summary.liveTurn : nil)
    }

    public func apply() async {
        guard canApply, let request = applyRequest() else { return }
        await perform { [client] in try await client.apply(request) }
    }

    public var canUndo: Bool {
        !isBusy && !isCarried && interrupted == nil && summary?.undoableApplyId != nil
    }

    public func undo() async {
        guard canUndo, let applyId = summary?.undoableApplyId else { return }
        let ref = ApplyRef(runId: runId, applyId: applyId)
        await perform { [client] in try await client.undo(ref) }
    }

    /// Finish or Undo for an interrupted apply.
    public func resume(_ choice: ResumeApplyChoice) async {
        guard !isBusy, let pending = interrupted, pending.choices.contains(choice) else { return }
        let request = ResumeApplyRequest(
            runId: runId, applyId: pending.applyId, choice: choice)
        await perform { [client] in try await client.resumeApply(request) }
    }

    public var canDiscard: Bool {
        guard !isLive, !isBusy, !isCarried, interrupted == nil, let summary else { return false }
        return summary.changeSet.state == .pending || summary.changeSet.state == .partial
    }

    public func discard() async {
        guard canDiscard, let summary else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let updated = try await client.discard(
                ChangeSetRef(runId: runId, changeSetId: summary.changeSet.id))
            self.summary = updated
            result = nil
            selection = []
            conflictPaths = []
            resolutions = [:]
            try await loadRows()
            errorText = nil
            didChange?()
        } catch {
            errorText = Self.describe(error)
        }
    }

    private func perform(_ call: @Sendable () async throws -> ApplyResult) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let appliedBefore = Set(
            rows.filter { $0.change.decision == .applied }.map(\.change.path))
        do {
            let reply = try await call()
            result = reply
            errorText = nil
            // The daemon's own account of the change set is used when it sent one; the rows are
            // read again either way, because decisions changed.
            if let updated = reply.changeSet { summary = updated }
            try await loadRows()
            settle(after: reply, appliedBefore: appliedBefore)
            didChange?()
        } catch {
            errorText = Self.describe(error)
        }
    }

    /// Brings selection and conflicts in line with the rows after a reply.
    private func settle(after reply: ApplyResult, appliedBefore: Set<String>) {
        switch reply.status {
        case .applied:
            conflictPaths = Set(reply.rows.filter { $0.outcome == .conflict }.map(\.path))
        case .rolledBack:
            // Nothing changed: the selection stays so the person can untick the stopping row.
            break
        case .undone:
            conflictPaths = []
            resolutions = [:]
        }
        resolutions = resolutions.filter { conflictPaths.contains($0.key) }
        let selectable = Set(rows.filter(Self.isSelectable).map(\.change.path))
        selection = selection.intersection(selectable)
        if reply.status == .undone {
            // Only the rows this Undo made pending again get their default ticks. A row the
            // person left unticked before the apply stays unticked.
            let restored = rows.filter {
                appliedBefore.contains($0.change.path) && Self.isTickedByDefault($0)
            }
            selection.formUnion(restored.map(\.change.path))
        }
    }

    // MARK: Texts

    /// "12 files · +340 −58 · checkpoint at 10:24:05". Lines are left out when the
    /// daemon has no count. The trigger "(run end)" is not in the reply, so it is
    /// left out.
    public var headerText: String {
        guard let summary else { return "No changes" }
        var parts = [summary.total == 1 ? "1 file" : "\(summary.total) files"]
        if let stats = summary.changeSet.stats, let added = stats.addedLines,
            let removed = stats.removedLines
        {
            parts.append("+\(added) \u{2212}\(removed)")
        }
        parts.append("checkpoint at " + Self.clock(summary.changeSet.createdAt, timeZone))
        return parts.joined(separator: " · ")
    }

    public var attentionChipText: String? {
        let n = attentionCount
        return n == 0 ? nil : (n == 1 ? "1 needs attention" : "\(n) need attention")
    }

    public var conflictChipText: String? {
        let n = conflictCount
        return n == 0 ? nil : (n == 1 ? "1 conflict" : "\(n) conflicts")
    }

    /// The text of the incomplete-checkpoint warning, when it applies.
    public var warningText: String? {
        summary?.warning
            ?? (summary?.changeSet.incomplete == true ? ChangeSetWarning.incomplete : nil)
    }

    /// Why a flagged file needs a careful read, shown above its diff.
    public func attentionReason(for row: ChangeRow) -> String? {
        let flags = row.change.flags
        if flags.contains(.notAppliable) {
            return row.change.reason ?? "Aviary never applies this kind of change."
        }
        if flags.contains(.protected) {
            if row.change.path == "package.json" {
                return "package.json scripts run during installs and builds. "
                    + "Read this change before applying it."
            }
            return "This is a protected file. Read this change before applying it."
        }
        return Self.flagReasons.first { flags.contains($0.flag) }?.text
    }

    /// The reasons that hold beside a protected file, the weightiest first.
    static let flagReasons: [(flag: ChangeFlag, text: String)] = [
        (.hiddenChars, "The name or the text holds hidden characters. They are shown as markers."),
        (.executableAdded, "This change makes the file executable."),
        (.large, "This file is large."),
    ]

    /// One tooltip per flag, in a fixed order.
    public func flagTooltips(for row: ChangeRow) -> [String] {
        ChangeFlag.allCases.filter { row.change.flags.contains($0) }.map(Self.tooltip)
    }

    public static func tooltip(_ flag: ChangeFlag) -> String {
        switch flag {
        case .protected: "Protected file"
        case .executableAdded: "Permission change: made executable"
        case .symlink: "Symbolic link"
        case .special: "Special file"
        case .hiddenChars: "Hidden characters"
        case .large: "Large file"
        case .binary: "Binary file"
        case .ignored: "Ignored by .gitignore"
        case .notAppliable: "Aviary does not apply this change"
        }
    }

    /// The letter of a change kind: A, M, D or R. Other kinds show M.
    public static func letter(_ kind: ChangeKind) -> String {
        switch kind {
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .modified, .modeChanged, .typeChanged: "M"
        }
    }

    /// The window's account of the last reply.
    public var outcome: ReviewOutcome? {
        guard let result else { return nil }
        let kept = result.kept.map { "\(Self.named($0.path)): \(ReviewText.marked($0.reason))" }
        if result.undoPending {
            return ReviewOutcome(
                kind: .undoPending,
                headline: "The reversal did not finish. The project may be partly changed.",
                details: ["Choose Finish or Undo to settle it."], stoppedRow: nil, kept: kept)
        }
        switch result.status {
        case .applied:
            // What was not written comes first: the window shows only the first lines at once.
            let left = result.rows.filter { $0.outcome == .failed || $0.outcome == .refused }
            var details = left.map { "Not written: " + Self.withReason($0) }
            let conflicts = result.rows.filter { $0.outcome == .conflict }.count
            if conflicts > 0 {
                details.insert(Self.count(conflicts, "file") + " need a choice", at: 0)
            }
            let skipped = result.rows.filter { $0.outcome == .skipped }.count
            if skipped > 0 { details.append(Self.count(skipped, "file") + " kept as it was") }
            let both = result.rows.filter { $0.keptBothPath != nil }
            for row in both {
                details.append(
                    "Agent's version of \(Self.named(row.path)) written to "
                        + Self.named(row.keptBothPath ?? ""))
            }
            return ReviewOutcome(
                kind: .applied,
                headline: AppliedNotice.text(
                    count: Self.appliedCount(result), project: projectName),
                details: details, stoppedRow: nil, kept: kept,
                unfinished: conflicts > 0 || !left.isEmpty)
        case .rolledBack:
            var details = ["Nothing was applied. The project is as it was."]
            if let message = result.error?.message { details.append(ReviewText.marked(message)) }
            var stopped: String?
            if let row = Self.stoppingRow(result.rows) {
                stopped = Self.withReason(row)
                details.append("Untick that file and apply again.")
            }
            return ReviewOutcome(
                kind: .rolledBack, headline: "The apply was rolled back", details: details,
                stoppedRow: stopped, kept: kept)
        case .undone:
            return ReviewOutcome(
                kind: .undone,
                headline: kept.isEmpty
                    ? "Undone" : "Undone, except \(Self.count(kept.count, "file"))",
                details: [], stoppedRow: nil, kept: kept, unfinished: !kept.isEmpty)
        }
    }

    /// The row that stopped a rolled-back apply: the first one the daemon marked
    /// refused or failed, else the first one that carries a reason.
    static func stoppingRow(_ rows: [ApplyRowResult]) -> ApplyRowResult? {
        rows.first { $0.outcome == .refused || $0.outcome == .failed }
            ?? rows.first { $0.reason != nil }
    }

    /// A path of the run inside a sentence of the app.
    private static func named(_ path: String) -> String {
        ReviewText.quoted(ChangePathDisplay.display(path))
    }

    private static func withReason(_ row: ApplyRowResult) -> String {
        named(row.path) + (row.reason.map { ": \(ReviewText.marked($0))" } ?? "")
    }

    private static func count(_ n: Int, _ noun: String) -> String {
        n == 1 ? "1 \(noun)" : "\(n) \(noun)s"
    }

    private static func clock(_ micros: EpochMicroseconds, _ zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Formatting.date(from: micros))
    }

    static func describe(_ error: Error) -> String {
        if let known = error as? AviaryError { return known.message }
        return "The background service did not answer."
    }
}
