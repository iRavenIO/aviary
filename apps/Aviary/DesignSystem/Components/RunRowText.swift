import Foundation

// Pure text and logic behind RunRow, SidebarRunItem and SwimlaneStrip (spec 5.1, 5.2, 4.6), so
// `swift test` checks them without rendering a view.

/// One relaxed posture segment shown as a small icon in a run row (5.2).
public enum RelaxedPostureIcon: String, Sendable, CaseIterable {
    case filesDirect, networkOpen, guestRoot

    public var symbol: String {
        switch self {
        case .filesDirect: "pencil.line"
        case .networkOpen: "globe"
        case .guestRoot: "person.badge.key"
        }
    }

    /// The tooltip, naming the segment (the words are those of 4.3).
    public var tooltip: String {
        switch self {
        case .filesDirect: "Files: \(PostureChoices.filesDirect.word)"
        case .networkOpen: "Network: \(PostureChoices.networkOpen.word)"
        case .guestRoot: "Guest user: \(PostureChoices.guestRoot.word)"
        }
    }

    /// What VoiceOver reads (4.8 gives the files wording).
    public var spoken: String {
        switch self {
        case .filesDirect: "Files: direct, the agent writes your folder"
        case .networkOpen: "Network: open, monitored"
        case .guestRoot: "Guest user: root in the VM"
        }
    }
}

/// Entries of the row's ... menu (5.2).
public enum RunRowAction: String, Sendable, CaseIterable {
    case open = "Open"
    case reviewChanges = "Review changes"
    case stop = "Stop"
    case attach = "Attach"
    case copyRunID = "Copy run ID"
    case delete = "Delete"
}

public enum RunRowText {
    // MARK: Run state groups

    public static func isActive(_ state: RunState) -> Bool {
        switch state {
        case .queued, .starting, .running, .paused: true
        case .completed, .failed, .interrupted: false
        }
    }

    // MARK: Durations

    /// "45s", "12m 34s", "1h 05m".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)h \(String(format: "%02d", minutes))m" }
        if minutes > 0 { return "\(minutes)m \(String(format: "%02d", secs))s" }
        return "\(secs)s"
    }

    /// "38m ago", "2h ago", "3d ago".
    // Spec is silent: below one minute the age reads "just now".
    public static func age(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "just now" }
        if total < 3600 { return "\(total / 60)m ago" }
        if total < 86400 { return "\(total / 3600)h ago" }
        return "\(total / 86400)d ago"
    }

    /// Elapsed time at the right of a sidebar item: "12m".
    // Spec is silent: under a minute shows seconds ("45s"), from one hour "1h 5m".
    public static func shortElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
    }

    // MARK: Row text

    /// "Running · 12m 34s", "Completed · 38m ago", "Queued · memory". Active runs show the
    /// elapsed time, finished runs the time since they ended.
    public static func subtitle(
        state: RunState, queueReason: QueueReason? = nil, elapsed: TimeInterval? = nil,
        endedAgo: TimeInterval? = nil
    ) -> String {
        let word = ComponentText.stateText(state, queueReason: queueReason)
        let tail: String?
        if isActive(state) {
            tail = (state == .queued || state == .starting) ? nil : elapsed.map(duration)
        } else {
            tail = endedAgo.map(age)
        }
        guard let tail else { return word }
        return "\(word) · \(tail)"
    }

    /// Posture icons of a row: one for each relaxed segment only. A strict run has none.
    public static func postureIcons(
        filesDirect: Bool, networkOpen: Bool, guestRoot: Bool
    ) -> [RelaxedPostureIcon] {
        var icons: [RelaxedPostureIcon] = []
        if filesDirect { icons.append(.filesDirect) }
        if networkOpen { icons.append(.networkOpen) }
        if guestRoot { icons.append(.guestRoot) }
        return icons
    }

    /// The menu entries for a run. Review changes only on an Isolated workspace; Stop and
    /// Attach on active runs; Delete only on finished runs (5.2).
    public static func menu(state: RunState, isolatedWorkspace: Bool) -> [RunRowAction] {
        var items: [RunRowAction] = [.open]
        if isolatedWorkspace { items.append(.reviewChanges) }
        if isActive(state) { items.append(contentsOf: [.stop, .attach]) }
        items.append(.copyRunID)
        if !isActive(state) { items.append(.delete) }
        return items
    }

    /// The VoiceOver label of a whole row.
    public static func spoken(
        title: String, subtitle: String, change: String, icons: [RelaxedPostureIcon]
    ) -> String {
        var parts = [title, subtitle, change]
        parts.append(contentsOf: icons.map(\.spoken))
        return parts.joined(separator: ". ")
    }

    // MARK: Sidebar

    /// SF Symbol before a finished run in RECENT: checkmark, cross or stop (5.1).
    public static func recentSymbol(_ state: RunState) -> String {
        switch state {
        case .completed: "checkmark"
        case .failed: "xmark"
        default: "stop.circle"
        }
    }

    /// The text at the right of a sidebar item: elapsed for ACTIVE, age for RECENT.
    public static func sidebarTrailing(
        state: RunState, elapsed: TimeInterval?, endedAgo: TimeInterval?
    ) -> String {
        if isActive(state) { return elapsed.map(shortElapsed) ?? "" }
        return endedAgo.map(age) ?? ""
    }

    public static func sidebarSpoken(
        agent: String, project: String, state: RunState, trailing: String
    ) -> String {
        let when = trailing.isEmpty ? "" : ", \(trailing)"
        return "\(agent), \(project), \(state.word)\(when)"
    }
}

// MARK: - Swimlane layout

/// One mark on the swimlane strip, in seconds from the start of the run.
public struct SwimlaneItem: Sendable, Hashable, Identifiable {
    public let id: Int
    /// The event type: decides lane and colour (4.3).
    public let type: TimelineType
    public let start: TimeInterval
    public let end: TimeInterval
    /// A TOOL segment whose call failed is drawn red.
    public let failed: Bool

    public init(
        id: Int, type: TimelineType, start: TimeInterval, end: TimeInterval? = nil,
        failed: Bool = false
    ) {
        self.id = id
        self.type = type
        self.start = start
        self.end = end ?? start
        self.failed = failed
    }

    public static func type(named word: String) -> TimelineType {
        Tokens.timelineTypes.first { $0.word == word }!
    }
}

/// A placed rectangle in points inside a lane of the given width.
public struct SwimlaneFrame: Sendable, Hashable {
    public let x: Double
    public let width: Double
}

public enum SwimlaneLayout {
    /// Spec 5.4: marks are at least 4 pt wide.
    public static let minimumMarkWidth = 4.0

    /// Lanes a mark is drawn in: Input, Model, Tools by type; GAP and ALERT span all lanes;
    /// PROCESS, FILE and NET nest under their tool and have no lane of their own.
    public static func lanes(for type: TimelineType) -> [TimelineLane] {
        if type.word == "GAP" || type.word == "ALERT" { return TimelineLane.allCases }
        return type.lane.map { [$0] } ?? []
    }

    /// Position of a span on a lane `width` points wide for a run of `duration` seconds.
    /// Never narrower than 4 pt and never past the right edge.
    public static func frame(
        start: TimeInterval, end: TimeInterval, duration: TimeInterval, width: Double
    ) -> SwimlaneFrame {
        guard duration > 0, width > 0 else { return SwimlaneFrame(x: 0, width: 0) }
        let scale = width / duration
        let markWidth = min(width, max(minimumMarkWidth, (end - start) * scale))
        let x = min(max(0, start * scale), width - markWidth)
        return SwimlaneFrame(x: x, width: markWidth)
    }

    /// The marks drawn in one lane, without the gap bands and alerts that span all lanes.
    public static func items(in lane: TimelineLane, of all: [SwimlaneItem]) -> [SwimlaneItem] {
        all.filter {
            $0.type.word != "GAP" && $0.type.word != "ALERT" && $0.type.lane == lane
        }
    }

    public static func bands(of all: [SwimlaneItem]) -> [SwimlaneItem] {
        all.filter { $0.type.word == "GAP" }
    }

    public static func alerts(of all: [SwimlaneItem]) -> [SwimlaneItem] {
        all.filter { $0.type.word == "ALERT" }
    }

    /// VoiceOver text for the whole strip.
    public static func spoken(_ all: [SwimlaneItem], duration: TimeInterval) -> String {
        let gaps = bands(of: all).count
        let marks = all.count - gaps
        let gapText =
            gaps == 0 ? "no monitoring gaps" : "\(gaps) monitoring \(gaps == 1 ? "gap" : "gaps")"
        return "Timeline of \(RunRowText.duration(duration)), lanes Input, Model and Tools, "
            + "\(marks) \(marks == 1 ? "mark" : "marks"), \(gapText)"
    }
}
