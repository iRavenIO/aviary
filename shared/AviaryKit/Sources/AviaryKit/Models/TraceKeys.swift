/// The key names of the trace contract (`docs/trace-contract.md`) in an event's `attrs`. An
/// adapter writes them and the app reads them; both use these constants.
public enum TraceKeys {
    // Steps (contract section 2).
    public static let turn = "turn"
    public static let model = "model"
    public static let part = "part"
    public static let tool = "tool"
    public static let input = "input"
    public static let durationMs = "durationMs"
    public static let exitCode = "exitCode"
    public static let note = "note"

    // Session use of a `context` event (contract section 3).
    public static let contextWindow = "contextWindow"
    public static let contextTokens = "contextTokens"
    public static let inputTokens = "inputTokens"
    public static let outputTokens = "outputTokens"
    public static let cacheReadTokens = "cacheReadTokens"
    public static let cacheWriteTokens = "cacheWriteTokens"
    public static let costUsd = "costUsd"

    // Host numbers of `net` and `blocked` events.
    public static let bytesUp = "bytesUp"
    public static let bytesDown = "bytesDown"
}
