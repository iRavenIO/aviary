import AviaryKit
import Foundation

/// The ends of background tasks: the `system` events with the note `task-ended`, which the adapter
/// writes when the agent is told that a task has ended.
struct TaskEnds {
    struct End: Equatable {
        let state: BackgroundTaskState
        let ts: EpochMicroseconds
        let eventId: Int
    }

    private var byCall: [String: End] = [:]
    private var byTask: [String: End] = [:]

    init(_ events: [Event]) {
        for event in events
        where event.kind == .system && EventRows.textAttr(event, "note") == "task-ended" {
            let state: BackgroundTaskState =
                switch EventRows.textAttr(event, "taskState") {
                case "done": .ended
                case "failed": .failed
                case "stopped": .stopped
                default: .unknown
                }
            let end = End(state: state, ts: event.ts, eventId: event.id)
            if let call = event.toolUseId, byCall[call] == nil { byCall[call] = end }
            if let task = EventRows.textAttr(event, "taskId"), byTask[task] == nil {
                byTask[task] = end
            }
        }
    }

    func end(ofCall call: String?, taskId: String?) -> End? {
        call.flatMap { byCall[$0] } ?? taskId.flatMap { byTask[$0] }
    }
}
