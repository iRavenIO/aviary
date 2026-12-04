import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Background tasks group of the session panel (ruling G2): one line per task with its
/// command's first line, its state and its time. A click opens the task's window as a sheet.
/// Everything shown is guest text, drawn verbatim.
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

    var body: some View {
        let tasks = BackgroundTasks.tasks(from: events, runActive: runActive)
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Background tasks")
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            if tasks.isEmpty {
                Text(BackgroundTasks.emptyText)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                        if index > 0 { Divider().overlay(Color.av.separator) }
                        row(task)
                    }
                }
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
                Text(verbatim: EventRows.time(task.ts, timeZone: timeZone))
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .monospacedDigit()
            }
            .frame(minHeight: Tokens.RowHeight.tableRow)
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
