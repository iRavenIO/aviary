import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Background tasks group of the session panel (ruling G2; moved by the owner's word to the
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
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            if tasks.isEmpty {
                Text(BackgroundTasks.emptyText)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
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
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: task.title)
                    .font(Font.av(Tokens.textStyle("mono")))
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(task.state.word)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Self.color(task.state))
                    .fixedSize()
                Text(verbatim: EventRows.time(task.ts, timeZone: timeZone))
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .monospacedDigit()
                    .fixedSize()
            }
            // The group already pads its content, so the row adds only a little height.
            .padding(.vertical, Tokens.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(task.title), \(task.state.word)")
        .accessibilityHint("Opens the task")
    }

    static func color(_ state: BackgroundTaskState) -> Color {
        switch state {
        case .running: Color.av.stateRunning
        case .ended: Color.av.stateCompleted
        case .failed: Color.av.stateFailed
        case .unknown: Color.av.textTertiary
        }
    }
}
