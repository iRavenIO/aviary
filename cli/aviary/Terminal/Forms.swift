import AviaryKit
import Darwin
import Foundation

/// The keyboard and screen of a form. The live one is descriptor 0 in raw mode and standard
/// error; tests inject scripted keys and record what was drawn and whether the terminal was put
/// back.
protocol KeyTerminal: AnyObject {
    /// Raw mode on and the cursor hidden, and with `fullScreen` the alternate screen entered.
    /// False when the terminal cannot be put in raw mode; nothing is changed then.
    func enter(fullScreen: Bool) -> Bool
    /// One byte. With a timeout, nil means nothing came; without one, nil means the input
    /// ended. A thrown error ends the form as Esc does.
    func readByte(timeoutTenths: UInt8?) throws -> UInt8?
    func write(_ text: String)
    /// The alternate screen left (when `enter` entered it), raw mode off and the cursor shown.
    /// Called once on every path after a successful `enter`.
    func restore()
    /// The width of the terminal in columns, to count wrapped rows. 80 when it is not known.
    var columns: Int { get }
}

extension KeyTerminal {
    /// Raw mode on and the cursor hidden, on the normal screen: what a form uses.
    func enter() -> Bool { enter(fullScreen: false) }

    var columns: Int { 80 }
}

/// The sequences of the alternate screen, the full-screen view of `aviary` with no words.
enum AlternateScreen {
    static let enter = TerminalControl.enterAlternateScreen
    static let leave = TerminalControl.leaveAlternateScreen
}

/// The live terminal: descriptor 0 for keys, standard error for drawing.
final class LiveKeyTerminal: KeyTerminal {
    private var saved = termios()
    private var guardian: TerminalGuard?
    private var fullScreen = false

    func enter(fullScreen: Bool) -> Bool {
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { return false }
        var raw = saved
        cfmakeraw(&raw)
        raw.c_cc.16 = 1  // VMIN (index 16 on macOS)
        raw.c_cc.17 = 0  // VTIME (index 17 on macOS)
        // A terminating signal from outside still puts the terminal back, leaves the alternate
        // screen and shows the cursor.
        let guardian = TerminalGuard(
            descriptor: STDIN_FILENO, original: saved, showsCursor: true,
            leavesAlternateScreen: fullScreen)
        guardian.arm()
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            guardian.restore()
            return false
        }
        self.guardian = guardian
        self.fullScreen = fullScreen
        if fullScreen { write(AlternateScreen.enter) }
        write(TerminalControl.hideCursor)
        return true
    }

    func readByte(timeoutTenths: UInt8?) throws -> UInt8? {
        if let timeoutTenths {
            var settings = termios()
            guard tcgetattr(STDIN_FILENO, &settings) == 0 else { return nil }
            var timed = settings
            timed.c_cc.16 = 0
            timed.c_cc.17 = timeoutTenths
            tcsetattr(STDIN_FILENO, TCSANOW, &timed)
            defer { tcsetattr(STDIN_FILENO, TCSANOW, &settings) }
            var byte: UInt8 = 0
            return read(STDIN_FILENO, &byte, 1) == 1 ? byte : nil
        }
        while true {
            var byte: UInt8 = 0
            let count = read(STDIN_FILENO, &byte, 1)
            if count == 1 { return byte }
            if count < 0 && errno == EINTR { continue }
            return nil
        }
    }

    func write(_ text: String) {
        TerminalWriter.standardError.write(text)
    }

    var columns: Int { HomeServices.liveSize().columns }

    func restore() {
        if fullScreen { write(AlternateScreen.leave) }
        fullScreen = false
        write(TerminalControl.showCursor)
        guardian?.restore()  // the saved settings back, the signal handlers of before
        guardian = nil
    }
}

/// The forms of the CLI: a choice and the confirm of a delete. A form opens only when standard
/// input and output are terminals and the output is styled; otherwise the caller keeps its
/// behaviour of before (flags, a typed answer, or a refusal that names the flag).
enum Forms {
    /// The person's choice among `titles`, or nil when no form can open. Titles are cleaned
    /// before they are drawn; a title from the daemon may hold anything.
    static func choose(
        _ question: String, titles: [String], selected: Int = 0, context: CLIContext
    ) -> ChoiceMenuResult? {
        guard context.formsAllowed, let terminal = context.keys() else { return nil }
        return ChoiceMenu.run(
            titles: titles, style: context.style, terminal: terminal, question: question,
            selected: selected)
    }

    enum Confirmation: Equatable, Sendable {
        /// Go ahead: the person chose the action, or the flag was given.
        case confirmed
        /// The safe answer, Enter on the default, Esc or Ctrl-C.
        case declined
        /// No form could open and the flag was not given.
        case cannotAsk
    }

    /// The shared confirm. `keep` and `act` say in words what each answer does. `keep` comes
    /// first and is the default, so Enter alone never deletes.
    static func confirm(
        _ question: String, keep: String, act: String, yes: Bool, context: CLIContext
    ) -> Confirmation {
        if yes { return .confirmed }
        guard let result = choose(question, titles: [keep, act], context: context) else {
            return .cannotAsk
        }
        return result == .picked(1) ? .confirmed : .declined
    }

    /// `confirm` for a question that may also be answered on one typed line where no form can
    /// open: y or yes goes ahead, anything else and the end of the input do not.
    static func ask(
        _ question: String, keep: String, act: String, context: CLIContext
    ) -> Bool {
        switch confirm(question, keep: keep, act: act, yes: false, context: context) {
        case .confirmed: return true
        case .declined: return false
        case .cannotAsk:
            guard let word = typed(question + " [y/N] ", context: context) else { return false }
            return word == "y" || word == "yes"
        }
    }

    /// A question whose usual answer is to go on: `act` comes first, Enter takes it, and so
    /// does an empty typed line. Esc, Ctrl-C and the end of the input do not.
    static func askToGoOn(
        _ question: String, act: String, leave: String, context: CLIContext
    ) -> Bool {
        if let result = choose(question, titles: [act, leave], context: context) {
            return result == .picked(0)
        }
        guard let word = typed(question + " [Y/n] ", context: context) else { return false }
        return word.isEmpty || word == "y" || word == "yes"
    }

    /// One typed answer in small letters, or nil at the end of the input.
    private static func typed(_ question: String, context: CLIContext) -> String? {
        context.writeError(question)
        return context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Prints why nothing was deleted and returns the usage status.
    static func refuse(
        _ confirmation: Confirmation, what: String, flag: String = "--yes", context: CLIContext
    ) -> Int32 {
        switch confirmation {
        case .cannotAsk:
            context.printError(
                RunText.prefix + "\(what) needs a confirmation and this is not a terminal; "
                    + "run again with \(flag).")
        case .declined, .confirmed:
            context.printNote(RunText.prefix + "nothing was changed.")
        }
        return ExitStatus.usage
    }
}

/// The loading line of one action that waits: nothing for 300 ms, then
/// a spinner with one sentence on standard error. `end` leaves nothing behind, and the command
/// writes its one result line with `CLIContext.result`.
final class Waiting: @unchecked Sendable {
    private let view: SpinnerView
    private var ticker: Task<Void, Never>?

    /// `sentence` is the CLI's own text. `redraws` is false when other output flows below.
    init(_ sentence: String, context: CLIContext, redraws: Bool = true) {
        view = SpinnerView(
            sentence: sentence, style: context.style, clock: context.clock,
            writer: TerminalWriter { context.writeError($0) }, redraws: redraws)
        view.start()
        if context.liveTicks { ticker = view.startTicking() }
    }

    /// Checks the time: shows the line once it is due. Commands call it between steps, so the
    /// line shows even where no ticker runs.
    func tick() { view.tick() }

    /// A new sentence; text from the daemon must pass `SafeText` first.
    func update(_ sentence: String) { view.update(sentence: sentence) }

    /// A lasting line above the spinner.
    func note(_ line: String) { view.note(line) }

    /// Ends the line: a last check of the time, then the line is erased.
    func end() {
        view.tick()
        view.clear()
        ticker?.cancel()
        ticker = nil
    }

    deinit { ticker?.cancel() }
}

extension CLIContext {
    /// Whether a form with arrow keys may open.
    var formsAllowed: Bool { interactive && style.styled }

    /// Writes the one result line of an action: a success on standard output (or on standard
    /// error when standard output holds other data, `toError`), a failure or a warning on
    /// standard error. `text` must already be safe for the terminal.
    func result(_ outcome: TerminalStyle.Outcome, _ text: String, toError: Bool = false) {
        var line = style.status(outcome, text)
        if outcome == .failure && style.styled, let step = NextStep.after(problem: text) {
            line += "\n" + style.muted(step)
        }
        if outcome == .success && !toError { print(line) } else { printError(line) }
    }
}

extension ImageClient {
    /// `fail` as the one result line of an action that waited: the same text and status, through
    /// `TerminalStyle.status`.
    static func failResult(_ error: any Error, context: CLIContext) -> Int32 {
        if let error = error as? AviaryError {
            context.result(.failure, SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        }
        context.result(.failure, "the daemon could not answer.")
        return ExitStatus.failure
    }
}
