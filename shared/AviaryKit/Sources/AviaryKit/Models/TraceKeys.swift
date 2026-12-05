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

    // Context split of a `context` event (ruling H5): the sizes in bytes of the parts of the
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
    /// The class of the model call (amendment C44): `main`, `subagent`, `workflow`,
    /// `compaction` or `auxiliary`; absent counts as `main`. Read it with `Event.requestClass`.
    public static let requestClass = "requestClass"
    /// The MCP servers of the request (amendment C44): an array of objects with `server`,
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
