import AviaryKit

/// A run that has ended and has no `chainHead` was not
/// chained, so its log cannot be checked. The run row and the run page show a `legacy` tag.
public enum RunLegacy {
    public static func isLegacy(_ run: RunSummary) -> Bool {
        isLegacy(state: run.state, chainHead: run.chainHead)
    }

    public static func isLegacy(state: RunState, chainHead: String?) -> Bool {
        switch state {
        case .completed, .failed, .interrupted: return chainHead == nil
        case .queued, .starting, .running, .paused: return false
        }
    }
}
