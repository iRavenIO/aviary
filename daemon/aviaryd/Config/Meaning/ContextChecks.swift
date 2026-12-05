import AviaryKit
import Foundation

/// The checks of `run.context` (amendment C45) that the schema cannot express:
///
/// - `run.context.size` is `auto` or a whole number of tokens from `minimumSize` to
///   `maximumSize`; the schema checks only its form;
/// - `run.context.actAt` is above `run.context.warnAt`.
///
/// In one file the order is checked only when the file sets both marks. After the fold
/// (`RunConfigResolver.validateWhole`) it is checked on the effective values, so a level that
/// sets one mark is held to the other mark of another level or of the defaults.
public enum ContextChecks {
    /// The smallest context size a run may set.
    public static let minimumSize = 100_000
    /// The largest context size a run may set.
    public static let maximumSize = 1_000_000
    /// The value that leaves the size to the agent.
    public static let auto = "auto"

    /// `run.context.size` inside a `run` block.
    static let sizeKey = KeyPath(keys: "context", "size")
    /// `run.context.warnAt` inside a `run` block.
    static let warnKey = KeyPath(keys: "context", "warnAt")
    /// `run.context.actAt` inside a `run` block.
    static let actKey = KeyPath(keys: "context", "actAt")

    /// The size `text` names: `nil` for `auto`, the number of tokens otherwise. A value
    /// `sizeProblem(_:)` refuses reads as `nil` too.
    public static func tokens(_ text: String) -> Int? {
        guard sizeProblem(text) == nil, text != auto else { return nil }
        return Int(text)
    }

    /// The plain problem of a size with its hint, or `nil` when the size is valid.
    public static func sizeProblem(_ text: String) -> (problem: String, hint: String)? {
        if text == auto { return nil }
        let hint =
            "write auto, or \(minimumSize) to \(maximumSize) tokens in quotes, such as \"200000\""
        guard !text.isEmpty, text.allSatisfy({ ("0"..."9").contains($0) }), !text.hasPrefix("0"),
            let number = Int(text)
        else {
            return ("\(text.debugDescription) is not auto or a number of tokens", hint)
        }
        guard (minimumSize...maximumSize).contains(number) else {
            return (
                "\(text.debugDescription) is not between \(minimumSize) and \(maximumSize) tokens",
                hint
            )
        }
        return nil
    }

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            out += checkRun(block.path, block.node)
        }
        return out
    }

    /// Every finding for the `run` block `run` at `runPath`. The order of the marks is checked
    /// when the block holds both; an effective tree always does, through the defaults. A value
    /// of the wrong shape is skipped: the schema pass reports it.
    static func checkRun(_ runPath: KeyPath, _ run: ConfigNode) -> [Diagnostic] {
        var out: [Diagnostic] = []
        if let size = run.node(at: sizeKey), let text = size.string,
            let found = sizeProblem(text)
        {
            out.append(
                MeaningDiagnostic.make(
                    at: size.mark, path: KeyPath(runPath.components + sizeKey.components),
                    problem: found.problem, hint: found.hint))
        }
        let warn = run.node(at: warnKey)
        let act = run.node(at: actKey)
        if let warn, let act, let warnAt = warn.wholeNumber, let actAt = act.wholeNumber,
            actAt <= warnAt
        {
            let actPath = KeyPath(runPath.components + actKey.components)
            let warnPath = KeyPath(runPath.components + warnKey.components)
            out.append(
                MeaningDiagnostic.make(
                    at: act.mark, path: actPath,
                    problem:
                        "\(actPath) is \(actAt), which is not above \(warnPath), which is "
                        + "\(warnAt)",
                    hint: "set \(actPath) above \(warnPath), or \(warnPath) below \(actPath)",
                    related: warn.mark))
        }
        return out
    }
}
