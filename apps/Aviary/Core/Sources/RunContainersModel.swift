import AviaryKit
import Foundation
import Observation

/// The texts of the Containers tab.
public enum RunContainersText {
    public static let empty =
        "No containers in this run. `docker` and `docker compose` work in the run's terminal."
    /// The tab of a run that is not running, in place of the daemon's error.
    public static let notRunning =
        "The run is not running. Its containers show here while it runs."
    /// A running run whose agent has started no container.
    public static let noneYet =
        "When the agent starts one, it shows here."
    public static let unsupported =
        "This run's VM image is older than containers support. New runs have it."
    public static let loading = "Reading the run's containers…"
    /// The title of the group of containers outside a Compose project.
    public static let noProject = "Not in a Compose project"
    public static let pickLog = "Choose a container to see its log."
    public static let emptyLog = "No log lines yet."
    public static let missed = "Older lines are no longer kept."

    public static func removeQuestion(name: String) -> String {
        "Remove the container \(name)? Its log and its own files go with it."
    }

    /// The text of the state chip.
    public static func state(_ row: ContainerRow) -> String {
        switch row.state {
        case .running: "Running"
        case .created: "Created"
        case .exited: row.exitCode >= 0 ? "Exited (\(row.exitCode))" : "Exited"
        }
    }

    /// How long a running container has been up, at `now`; empty when it is not running.
    public static func uptime(_ row: ContainerRow, now: Date) -> String {
        guard row.state == .running, row.startedAt > 0 else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince1970) - row.startedAt)
        if seconds < 60 { return "Up \(seconds) s" }
        if seconds < 3600 { return "Up \(seconds / 60) min" }
        if seconds < 86_400 { return "Up \(seconds / 3600) h \(seconds % 3600 / 60) min" }
        return "Up \(seconds / 86_400) d \(seconds % 86_400 / 3600) h"
    }
}

/// The containers of one Compose project, or of none.
public struct ContainerGroup: Equatable, Sendable, Identifiable {
    /// The Compose project; empty for containers outside one.
    public let project: String
    public let rows: [ContainerRow]

    public var id: String { project }
    public var title: String { project.isEmpty ? RunContainersText.noProject : project }
}

/// What the Containers tab of one run shows: the run's containers
/// grouped by Compose project, and the log of the chosen one. It holds no view code.
///
/// The daemon watches a run's containers only while a client asked in the last ten seconds,
/// so the model asks every `pollInterval` while the tab is shown, and stops when it is hidden.
@MainActor @Observable
public final class RunContainersModel {
    /// Every text comes from the run's VM: the view shows it as plain text.
    public private(set) var containers: [ContainerRow] = []
    public private(set) var groups: [ContainerGroup] = []
    /// False when the run's image is older than containers; nil before the first reply.
    public private(set) var supported: Bool?
    public private(set) var hasLoaded = false
    public private(set) var errorText: String?
    /// The text of the last failed action; nil after a good one.
    public private(set) var actionError: String?
    /// The ids whose action was sent and whose next list has not come yet.
    public private(set) var busy: Set<String> = []
    /// The container whose removal waits for the person's answer.
    public private(set) var removalAsked: ContainerRow?

    /// The container whose log shows; nil for none.
    public private(set) var selectedId: String?
    /// The kept log of the chosen container, as plain text.
    public private(set) var logText = ""
    /// True when older lines of the log were dropped.
    public private(set) var logMissed = false
    public var searchText = ""
    /// The view keeps the end of the log in sight while this is on.
    public var isFollowing = true

    /// About two seconds, well inside the daemon's ten.
    public static let pollInterval: TimeInterval = 2
    /// The most log bytes the app keeps for the open log, as many as the daemon keeps.
    public static let logKeptBytes = ContainerLimits.logKeptBytes

    public let runId: String
    @ObservationIgnored private let client: any RunContainersClient
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var logBytes = Data()
    @ObservationIgnored private var logNext = 0

    public init(
        client: any RunContainersClient, runId: String, runActive: Bool,
        interval: TimeInterval = RunContainersModel.pollInterval,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.client = client
        self.runId = runId
        self.runActive = runActive
        self.interval = interval
        self.sleep = sleep
    }

    public var isPolling: Bool { task != nil }
    public var selected: ContainerRow? { containers.first { $0.id == selectedId } }
    /// Actions reach the run's VM only while the run is Running.
    public var canAct: Bool { runActive && supported == true }

    /// The lines of the log that hold the search text (any case); all with no search.
    public var shownLog: String {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return logText }
        return logText.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(needle) }
            .joined(separator: "\n")
    }

    // MARK: Polling

    /// The tab is shown: read now, then every `interval` while the run is active.
    public func show() {
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            while self.runActive && !Task.isCancelled {
                await self.sleep(self.interval)
                if Task.isCancelled { return }
                await self.refresh()
            }
            if !Task.isCancelled { self.task = nil }
        }
    }

    /// The tab is hidden: stop asking, so the daemon stops watching.
    public func hide() {
        task?.cancel()
        task = nil
    }

    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if task != nil || active { show() }
    }

    /// One read of the list and, with a container chosen, of its log.
    public func refresh() async {
        await loadList()
        if selectedId != nil { await loadLog() }
    }

    private func loadList() async {
        do {
            let reply = try await client.containers(ContainersRequest(runId: runId))
            hasLoaded = true
            errorText = nil
            supported = reply.supported
            apply(reply.supported ? reply.containers : [])
        } catch {
            hasLoaded = true
            errorText = Self.text(of: error, otherwise: "The run's containers could not be read.")
        }
    }

    private func apply(_ rows: [ContainerRow]) {
        if rows != containers {
            // The outcome of an action shows in the next list.
            busy = []
            containers = rows
            groups = Self.group(rows)
        } else if !busy.isEmpty {
            busy = busy.filter { id in rows.contains { $0.id == id } }
        }
        if let id = selectedId, !rows.contains(where: { $0.id == id }) { clearLog(select: nil) }
        if let asked = removalAsked, !rows.contains(where: { $0.id == asked.id }) {
            removalAsked = nil
        }
    }

    /// Groups by Compose project, projects by name and the containers outside one last; the
    /// containers of a group by name.
    public static func group(_ rows: [ContainerRow]) -> [ContainerGroup] {
        let byProject = Dictionary(grouping: rows, by: \.project)
        let projects = byProject.keys.sorted { lhs, rhs in
            if lhs.isEmpty != rhs.isEmpty { return rhs.isEmpty }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        return projects.map { project in
            ContainerGroup(
                project: project,
                rows: (byProject[project] ?? []).sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                })
        }
    }

    // MARK: The log

    /// Opens the log of a container of the list, from the start of what the daemon keeps.
    public func select(_ id: String?) async {
        guard id != selectedId else { return }
        clearLog(select: id)
        if id != nil { await loadLog() }
    }

    private func clearLog(select id: String?) {
        selectedId = id
        logBytes = Data()
        logNext = 0
        logText = ""
        logMissed = false
    }

    private func loadLog() async {
        guard let id = selectedId else { return }
        let request = ContainerLogRequest(runId: runId, id: id, after: logNext)
        guard let reply = try? await client.containerLog(request) else { return }
        // The person chose another container while the call was out.
        guard reply.id == selectedId, request.after == logNext else { return }
        if !reply.supported {
            supported = false
            return
        }
        if reply.missed {
            logBytes = Data()
            logMissed = true
        }
        logNext = reply.next
        guard !reply.data.isEmpty || reply.missed else { return }
        logBytes.append(reply.data)
        if logBytes.count > Self.logKeptBytes {
            logBytes = Data(logBytes.suffix(Self.logKeptBytes))
            // Start at a whole line.
            if let newline = logBytes.firstIndex(of: 0x0A) {
                logBytes = Data(logBytes[logBytes.index(after: newline)...])
            }
            logMissed = true
        }
        logText = Self.plainText(logBytes)
    }

    /// The bytes as text a person can read: invalid UTF-8 becomes U+FFFD, terminal escape
    /// sequences and other control characters are dropped, tabs and line ends stay.
    public static func plainText(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        var out = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            switch scalar.value {
            case 0x1B:
                // ESC [ ... final byte (CSI) or ESC ] ... BEL or ESC \ (OSC); else one byte.
                guard let kind = scalars.next() else { break }
                if kind == "[" {
                    while let next = scalars.next(), !(0x40...0x7E).contains(next.value) {}
                } else if kind == "]" {
                    var previous: Unicode.Scalar?
                    while let next = scalars.next() {
                        if next.value == 0x07 || (previous?.value == 0x1B && next == "\\") {
                            break
                        }
                        previous = next
                    }
                }
            case 0x09, 0x0A: out.append(scalar)
            case 0x0D: break
            case 0x00...0x1F, 0x7F...0x9F: break
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: Actions

    /// Start, stop or restart at once. Remove only asks first: `confirmRemoval` sends it.
    public func perform(_ action: ContainerActionKind, on id: String) async {
        if action == .remove {
            removalAsked = containers.first { $0.id == id }
            return
        }
        await send(action, on: id)
    }

    /// The person said yes to the asked removal.
    public func confirmRemoval() async {
        guard let row = removalAsked else { return }
        removalAsked = nil
        await send(.remove, on: row.id)
    }

    public func cancelRemoval() {
        removalAsked = nil
    }

    private func send(_ action: ContainerActionKind, on id: String) async {
        guard canAct, containers.contains(where: { $0.id == id }) else { return }
        busy.insert(id)
        do {
            _ = try await client.containerAction(
                ContainerActionRequest(runId: runId, id: id, action: action))
            actionError = nil
            await loadList()
        } catch {
            busy.remove(id)
            actionError = Self.text(of: error, otherwise: "The container could not be changed.")
        }
    }

    private static func text(of error: Error, otherwise: String) -> String {
        (error as? AviaryError)?.message ?? otherwise
    }
}
