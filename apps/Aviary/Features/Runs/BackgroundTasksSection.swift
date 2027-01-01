import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Background tasks group of the session panel (moved to the
/// top of the Session settings list, closed by default): one line per task with its command's
/// first line, its state and its time. A click opens the task's window as a sheet. Everything
/// shown is guest text, drawn verbatim. This view is what the group shows when it is open; the
/// group row itself comes from `group(runId:events:runActive:loader:)`.
struct BackgroundTasksSection: View {
    let runId: String
    let events: [Event]
    let runActive: Bool
    /// Nil while the panel has no blob loader; the window then shows what the events hold.
    let loader: (any EventBlobLoading)?
    let timeZone: TimeZone
    @State private var openId: Int?

    init(
        runId: String, events: [Event], runActive: Bool, loader: (any EventBlobLoading)? = nil,
        timeZone: TimeZone = .current
    ) {
        self.runId = runId
        self.events = events
        self.runActive = runActive
        self.loader = loader
        self.timeZone = timeZone
    }

    /// The title of the group in the Session settings list.
    static let groupTitle = "Background tasks"

    /// The summary of the closed group: the number of tasks, or None.
    static func summary(count: Int) -> String {
        count == 0 ? "None" : "\(count)"
    }

    /// The group row of the Session settings list, closed unless the list opens it.
    static func group(
        runId: String, events: [Event], runActive: Bool, loader: (any EventBlobLoading)?
    ) -> SettingsLeadingGroup {
        let count = BackgroundTasks.tasks(from: events, runActive: runActive).count
        return SettingsLeadingGroup(
            title: groupTitle, summary: summary(count: count),
            content: BackgroundTasksSection(
                runId: runId, events: events, runActive: runActive, loader: loader))
    }

    var body: some View {
        let tasks = BackgroundTasks.tasks(from: events, runActive: runActive)
        VStack(alignment: .leading, spacing: 0) {
            if tasks.isEmpty {
                Text(BackgroundTasks.emptyText)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(tasks, id: \.id) { task in row(task) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .sheet(
            isPresented: Binding(get: { openId != nil }, set: { if !$0 { openId = nil } })
        ) {
            if let openId {
                BackgroundTaskSheet(
                    runId: runId, events: events, taskId: openId, runActive: runActive,
                    loader: loader, timeZone: timeZone, onClose: { self.openId = nil })
            }
        }
    }

    private func row(_ task: RunBackgroundTask) -> some View {
        Button {
            openId = task.id
        } label: {
            // The panel is narrow, so the state and the time stand under the command.
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: task.title)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    Image(systemName: Self.symbol(task.state))
                        .font(.av(symbol: Tokens.SymbolSize.regular))
                        .foregroundStyle(Self.color(task.state))
                        .accessibilityHidden(true)
                    Text(task.state.word)
                    Spacer(minLength: Tokens.Spacing.s)
                    TimelineView(.periodic(from: .now, by: task.state == .running ? 1 : 3600)) {
                        Text(verbatim: time(task, now: $0.date)).monospacedDigit()
                    }
                }
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
            }
        }
        .buttonStyle(ContextRowButtonStyle())
        // The ground of the row reaches to the edges of the group.
        .padding(.horizontal, -Tokens.Spacing.m)
        .help(task.title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(task.title), \(task.state.word)")
        .accessibilityHint("Opens the task")
    }

    /// When the task started, and how long it runs or ran when the data says so.
    private func time(_ task: RunBackgroundTask, now: Date) -> String {
        let start = EventRows.time(task.ts, timeZone: timeZone)
        let end =
            task.endTs
            ?? (task.state == .running ? Int64(now.timeIntervalSince1970 * 1_000_000) : nil)
        guard let end, end >= task.ts else { return start }
        return "\(start) \u{00B7} \(Formatting.duration(Double(end - task.ts) / 1_000_000))"
    }

    /// The icon beside the word of a state.
    static func symbol(_ state: BackgroundTaskState) -> String {
        switch state {
        case .running: Tokens.Icons.State.running.symbol
        case .ended: "checkmark.circle"
        case .failed: Tokens.Icons.State.failed.symbol
        case .stopped: Tokens.Icons.State.stopped.symbol
        case .unknown: "questionmark.circle"
        }
    }

    static func color(_ state: BackgroundTaskState) -> Color {
        switch state {
        case .running: Color.av.stateRunning
        case .ended: Color.av.stateCompleted
        case .failed: Color.av.stateFailed
        case .stopped, .unknown: Color.av.textTertiary
        }
    }
}
