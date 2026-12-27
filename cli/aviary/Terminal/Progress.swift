import Darwin
import Foundation

/// The time source of the progress views, in nanoseconds of a monotonic clock. Tests inject a
/// scripted clock, so no test sleeps or depends on the wall clock.
struct TerminalClock: Sendable {
    let nanoseconds: @Sendable () -> UInt64

    static let live = TerminalClock { DispatchTime.now().uptimeNanoseconds }

    /// A clock that never moves: nothing is ever due. The default of a test context, so no test
    /// output depends on how fast the machine is.
    static let frozen = TerminalClock { 0 }
}

/// Where the progress views write. The live writer is standard error, so standard output stays
/// clean for what a command prints.
struct TerminalWriter: Sendable {
    let write: @Sendable (String) -> Void

    static let standardError = TerminalWriter { text in
        let bytes = Array(text.utf8)
        var done = 0
        while done < bytes.count {
            let count = bytes[done...].withUnsafeBytes {
                Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count)
            }
            if count <= 0 { return }
            done += count
        }
    }
}

/// The rule of G9: an action shows what it is doing once it has taken this long.
enum ProgressTiming {
    static let showAfterNanoseconds: UInt64 = 300_000_000
    /// How often the live ticker redraws at a styled terminal.
    static let tickInterval: Duration = .milliseconds(80)
}

// MARK: Spinner

/// A spinner with one sentence. Rendering is pure; `SpinnerView` adds the clock and the writer.
enum Spinner {
    static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// The line for frame `tick`: styled, an accent frame and the sentence; plain, the sentence
    /// with three dots.
    static func line(sentence: String, tick: Int, style: TerminalStyle) -> String {
        guard style.styled else { return sentence + "..." }
        return style.accent(frame(tick)) + " " + sentence
    }

    /// The frame for `tick`, any whole number.
    static func frame(_ tick: Int) -> String {
        frames[((tick % frames.count) + frames.count) % frames.count]
    }
}

/// The live spinner of one action. Nothing shows for the first 300 ms. After that a styled
/// terminal gets one line redrawn in place on each tick; plain output gets one line per change
/// of the sentence, with no carriage return and no cursor movement. `finish` ends with one
/// result line and leaves nothing else behind.
final class SpinnerView: @unchecked Sendable {
    private let style: TerminalStyle
    private let clock: TerminalClock
    private let writer: TerminalWriter
    private let lock = NSLock()
    private var sentence: String
    private var started: UInt64 = 0
    private var frameIndex = 0
    private var shown = false
    private var finished = false
    /// False when other output flows below the line (a build log): a styled terminal then gets
    /// the line once, with a line break, and no redraw in place.
    private let redraws: Bool

    /// `sentence` is the CLI's own text; text from a run must pass `SafeText` first.
    init(
        sentence: String, style: TerminalStyle, clock: TerminalClock, writer: TerminalWriter,
        redraws: Bool = true
    ) {
        self.sentence = sentence
        self.style = style
        self.clock = clock
        self.writer = writer
        self.redraws = redraws
    }

    /// Ends with no result line: the drawn line is erased, so the caller writes the result
    /// where it belongs (standard output for a success the command printed there before).
    func clear() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            if style.styled && shown && redraws { writer.write(TerminalControl.clearLine) }
        }
    }

    /// Writes `line` as a lasting line above the spinner, which is drawn again below it.
    func note(_ line: String) {
        lock.withLock {
            guard !finished else { return }
            let clear = style.styled && shown && redraws ? TerminalControl.clearLine : ""
            writer.write(clear + line + "\n")
            if style.styled && shown && redraws { drawIfDue(changed: false) }
        }
    }

    /// Notes the start time. Writes nothing.
    func start() {
        lock.withLock { started = clock.nanoseconds() }
    }

    /// Called by the ticker (or a test): shows or redraws the line once 300 ms have passed.
    func tick() {
        lock.withLock { drawIfDue(changed: false) }
    }

    /// Changes the sentence.
    func update(sentence: String) {
        lock.withLock {
            guard !finished, sentence != self.sentence else { return }
            self.sentence = sentence
            drawIfDue(changed: true)
        }
    }

    /// Ends with one result line.
    func finish(_ outcome: TerminalStyle.Outcome, _ text: String) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            let clear = style.styled && shown && redraws ? TerminalControl.clearLine : ""
            writer.write(clear + style.status(outcome, text) + "\n")
        }
    }

    private func drawIfDue(changed: Bool) {
        guard !finished, clock.nanoseconds() &- started >= ProgressTiming.showAfterNanoseconds
        else { return }
        if style.styled && !redraws {
            if !shown || changed {
                writer.write(Spinner.line(sentence: sentence, tick: 0, style: style) + "\n")
            }
        } else if style.styled {
            writer.write(
                TerminalControl.clearLine
                    + Spinner.line(sentence: sentence, tick: frameIndex, style: style))
            frameIndex += 1
        } else if !shown || changed {
            writer.write(Spinner.line(sentence: sentence, tick: 0, style: style) + "\n")
        }
        shown = true
    }

    /// Ticks every `interval` until `finish`. The only part that waits on real time; tests call
    /// `tick` themselves instead.
    func startTicking(interval: Duration = ProgressTiming.tickInterval) -> Task<Void, Never> {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled, !self.isFinished else { return }
                self.tick()
            }
        }
    }

    var isFinished: Bool { lock.withLock { finished } }
}

// MARK: Step bar

/// A bar of known steps. Rendering is pure; `StepBarView` adds the clock and the writer.
enum StepBar {
    enum State: Equatable, Sendable {
        case waiting, active, done, failed
    }

    struct Step: Equatable, Sendable {
        var title: String
        var state: State = .waiting

        init(_ title: String, state: State = .waiting) {
            self.title = title
            self.state = state
        }
    }

    /// The styled lines: one per step, a symbol for its state and, once it ended, the word.
    static func lines(_ steps: [Step], tick: Int, style: TerminalStyle) -> [String] {
        steps.map { step in
            switch step.state {
            case .done:
                return style.paint("✓", .success) + " " + step.title + "  "
                    + style.paint("done", .success)
            case .active:
                return style.accent(Spinner.frame(tick)) + " " + step.title
            case .waiting:
                return style.muted("·") + " " + style.muted(step.title)
            case .failed:
                return style.paint("✗", .failure) + " " + step.title + "  "
                    + style.paint("failed", .failure)
            }
        }
    }

    /// The one plain line for step `index` in its current state, as "step 2 of 4: title", with
    /// a word for the state.
    static func plainLine(_ steps: [Step], index: Int) -> String {
        let step = steps[index]
        let place = "step \(index + 1) of \(steps.count): \(step.title)"
        switch step.state {
        case .active: return place + "..."
        case .done: return "done: " + place
        case .failed: return "failed: " + place
        case .waiting: return "waiting: " + place
        }
    }
}

/// The live step bar. Nothing shows for the first 300 ms. A styled terminal then gets the
/// block of steps redrawn in place; plain output gets the active step when it first shows and
/// then one line per change. `finish` clears the block and ends with one result line.
final class StepBarView: @unchecked Sendable {
    private let style: TerminalStyle
    private let clock: TerminalClock
    private let writer: TerminalWriter
    private let lock = NSLock()
    private var steps: [StepBar.Step]
    private var started: UInt64 = 0
    private var frameIndex = 0
    private var drawnLines = 0
    private var shown = false
    private var finished = false

    /// `titles` are the CLI's own text; text from a run must pass `SafeText` first.
    init(titles: [String], style: TerminalStyle, clock: TerminalClock, writer: TerminalWriter) {
        self.steps = titles.map { StepBar.Step($0) }
        self.style = style
        self.clock = clock
        self.writer = writer
    }

    var current: [StepBar.Step] { lock.withLock { steps } }

    func start() {
        lock.withLock { started = clock.nanoseconds() }
    }

    func tick() {
        lock.withLock { drawIfDue(changed: nil) }
    }

    /// Sets the state of step `index`. An index out of range is ignored.
    func set(_ index: Int, _ state: StepBar.State) {
        lock.withLock {
            guard !finished, steps.indices.contains(index), steps[index].state != state else {
                return
            }
            steps[index].state = state
            drawIfDue(changed: index)
        }
    }

    func finish(_ outcome: TerminalStyle.Outcome, _ text: String) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            var out = ""
            if style.styled && drawnLines > 0 {
                out += TerminalControl.up(drawnLines) + "\r" + TerminalControl.clearBelow
            }
            writer.write(out + style.status(outcome, text) + "\n")
        }
    }

    var isFinished: Bool { lock.withLock { finished } }

    private func drawIfDue(changed: Int?) {
        guard !finished, clock.nanoseconds() &- started >= ProgressTiming.showAfterNanoseconds
        else { return }
        if style.styled {
            var out = drawnLines > 0 ? TerminalControl.up(drawnLines) : ""
            let lines = StepBar.lines(steps, tick: frameIndex, style: style)
            for line in lines { out += TerminalControl.clearLine + line + "\n" }
            writer.write(out)
            drawnLines = lines.count
            frameIndex += 1
        } else if !shown {
            // First showing: the step that is going on, else the one that just changed.
            let index = steps.lastIndex { $0.state == .active } ?? changed
            if let index { writer.write(StepBar.plainLine(steps, index: index) + "\n") }
        } else if let changed {
            writer.write(StepBar.plainLine(steps, index: changed) + "\n")
        }
        shown = true
    }

    func startTicking(interval: Duration = ProgressTiming.tickInterval) -> Task<Void, Never> {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled, !self.isFinished else { return }
                self.tick()
            }
        }
    }
}
