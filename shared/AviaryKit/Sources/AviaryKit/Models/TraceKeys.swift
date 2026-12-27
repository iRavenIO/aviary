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
    // Cache detail of a model request.
    /// Tokens written to the cache with the 5-minute lifetime; sent only when above zero.
    public static let cacheWrite5mTokens = "cacheWrite5mTokens"
    /// Tokens written to the cache with the 1-hour lifetime; sent only when above zero.
    public static let cacheWrite1hTokens = "cacheWrite1hTokens"
    /// Milliseconds from the start of the thread's previous request to the start of this one.
    public static let sinceLastMs = "sinceLastMs"
    /// What this request should find in the cache: the previous request's read plus write.
    public static let cacheExpectedTokens = "cacheExpectedTokens"
    /// `none`, `first`, `hit` or `miss` (see `cacheStates`).
    public static let cacheState = "cacheState"
    public static let cacheStates: Set<String> = ["none", "first", "hit", "miss"]
    // Fold of finished turns.
    /// The number of turns the fold replaced with a summary.
    public static let foldedTurns = "foldedTurns"
    /// The bytes the fold removed from the request.
    public static let foldedBytes = "foldedBytes"
    /// Why the gateway folded: `expired`, `full` or `kept` (see `foldReasons`).
    public static let foldReason = "foldReason"
    public static let foldReasons: Set<String> = ["expired", "full", "kept"]
    /// The two integer keys of a fold.
    public static let foldInts = [foldedTurns, foldedBytes]
    /// The four integer keys of the cache detail.
    public static let cacheDetailInts = [
        cacheWrite5mTokens, cacheWrite1hTokens, sinceLastMs, cacheExpectedTokens,
    ]

    // Context split of a `context` event: the sizes in bytes of the parts of the
    // request that led to the answer. All nine or none (events recorded before `otherBytes`
    // have the first eight); sizes only, never content.
    public static let systemPromptBytes = "systemPromptBytes"
    public static let toolDefsBytes = "toolDefsBytes"
    public static let mcpToolDefsBytes = "mcpToolDefsBytes"
    public static let userTextBytes = "userTextBytes"
    public static let agentTextBytes = "agentTextBytes"
    public static let toolCallsBytes = "toolCallsBytes"
    public static let toolResultsBytes = "toolResultsBytes"
    public static let remindersBytes = "remindersBytes"
    /// Blocks of other types: images, documents, redacted thinking.
    public static let otherBytes = "otherBytes"
    /// The class of the model call: `main`, `subagent`, `workflow`,
    /// `compaction` or `auxiliary`; absent counts as `main`. Read it with `Event.requestClass`.
    public static let requestClass = "requestClass"
    /// The MCP servers of the request: an array of objects with `server`,
    /// `tools` and `bytes`, at most 32, summing to `mcpToolDefsBytes`. Read it with
    /// `Event.mcpServers`.
    public static let mcpServers = "mcpServers"

    // Keys of every step (contract section 5).
    public static let origin = "origin"
    public static let thread = "thread"
    /// `1` when the step belongs to a side call of the agent.
    public static let side = "side"
    /// `call` or `result` on a `tool` event.
    public static let phase = "phase"
    public static let phaseCall = "call"
    public static let phaseResult = "result"
    public static let stopReason = "stopReason"

    // Names of the blobs an event can name (contract section 6).
    public static let blobRequestHeaders = "requestHeaders"
    public static let blobRequestBody = "requestBody"
    public static let blobResponseHeaders = "responseHeaders"
    public static let blobResponseBody = "responseBody"
    public static let blobText = "text"
    public static let requestBodyCut = "requestBodyCut"
    public static let responseBodyCut = "responseBodyCut"

    // Host numbers of `net` and `blocked` events.
    public static let bytesUp = "bytesUp"
    public static let bytesDown = "bytesDown"
}
