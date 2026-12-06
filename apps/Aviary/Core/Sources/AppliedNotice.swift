import AviaryKit
import Foundation
import Observation

/// What the Review window hands to the main window after it applied a change set in full (C64):
/// the run, its project, how many files were written and the apply Undo would reverse. The main
/// window shows it as a notice for a short while.
public struct AppliedNotice: Equatable, Sendable, Identifiable {
    public var runId: String
    /// The project's name, or nil when the window did not know it.
    public var project: String?
    public var count: Int
    /// The apply Undo would reverse, or nil when the daemon named none.
    public var applyId: String?

    public init(runId: String, project: String?, count: Int, applyId: String?) {
        self.runId = runId
        self.project = project
        self.count = count
        self.applyId = applyId
    }

    public var id: String { runId + "/" + (applyId ?? "") }

    /// "Applied 2 files to my-project.", or "Applied 2 files." with no project.
    public var text: String { Self.text(count: count, project: project) }

    /// The one sentence of an apply, shared by the window's headline and the notice.
    public static func text(count: Int, project: String?) -> String {
        let files = count == 1 ? "1 file" : "\(count) files"
        guard let project, !project.isEmpty else { return "Applied \(files)." }
        return "Applied \(files) to \(project)."
    }

    /// How long the main window shows the notice (C64).
    public static let shownSeconds: Double = 30
    /// How long the Review window waits before it closes after a full apply (C64).
    public static let closeDelaySeconds: Double = 1.5
}

/// The notice of a full apply that the Review window hands to the main window (C64). One at a
/// time; a newer one replaces it. Both waits of C64 go through `sleep`, so tests pass a fake
/// and no test waits on the clock.
@MainActor @Observable
public final class AppliedNotices {
    public static let shared = AppliedNotices()

    public private(set) var current: AppliedNotice?
    @ObservationIgnored private let sleep: SignInSleeper

    public init(sleep: @escaping SignInSleeper = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    public func show(_ notice: AppliedNotice) { current = notice }

    /// Clears `notice` if it is still the one shown.
    public func clear(_ notice: AppliedNotice) {
        if current == notice { current = nil }
    }

    /// The main window's wait: after `AppliedNotice.shownSeconds` it clears `notice` if it is
    /// still shown. A cancelled wait clears nothing. Returns true when it cleared the notice.
    @discardableResult public func expire(_ notice: AppliedNotice) async -> Bool {
        guard await wait(AppliedNotice.shownSeconds), current == notice else { return false }
        current = nil
        return true
    }

    /// The Review window's wait after a full apply: after `AppliedNotice.closeDelaySeconds`, if
    /// the window still holds `notice` (no Undo meanwhile), shows it here and returns true, so
    /// the window closes. A cancelled wait shows nothing and returns false.
    public func handOver(
        _ notice: AppliedNotice, stillHeld: () -> AppliedNotice?
    ) async -> Bool {
        guard await wait(AppliedNotice.closeDelaySeconds), stillHeld() == notice else {
            return false
        }
        show(notice)
        return true
    }

    /// False when the wait was cancelled.
    private func wait(_ seconds: Double) async -> Bool {
        do {
            try await sleep(.milliseconds(Int(seconds * 1000)))
        } catch {
            return false
        }
        return !Task.isCancelled
    }
}

/// Undo of one apply from outside the Review window: the notice of the main window and the row
/// of the Review page (C64).
public enum AppliedUndo {
    public static let failedSentence =
        "The undo did not finish. Open the review to see the state of the files."
    public static let unavailableSentence = "Aviary's background service is not available."

    /// Undoes the apply `applyId` of run `runId`. Nil when it was undone, else a sentence for
    /// the person.
    public static func run(
        client: (any ChangesClient)?, runId: String, applyId: String
    ) async -> String? {
        guard let client else { return unavailableSentence }
        do {
            let reply = try await client.undo(ApplyRef(runId: runId, applyId: applyId))
            return reply.status == .undone && !reply.undoPending ? nil : failedSentence
        } catch {
            return failedSentence
        }
    }
}
