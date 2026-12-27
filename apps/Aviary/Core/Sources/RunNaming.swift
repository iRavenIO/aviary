import AviaryKit
import Foundation

/// How a run is named: the project first, then the agent, as "Orchard · Claude Code".
/// The project's name is its folder's name, as Settings shows it.
public enum RunNaming {
    /// The separator of the two parts.
    public static let separator = "\u{00B7}"

    /// The folder's name, else the project id when the run has no folder.
    public static func project(_ run: RunSummary) -> String {
        let folder = URL(fileURLWithPath: run.cwd).lastPathComponent
        if run.cwd.isEmpty || folder.isEmpty || folder == "/" { return run.projectId }
        return folder
    }

    /// "Project · Agent".
    public static func name(_ run: RunSummary, agent: String) -> String {
        "\(project(run)) \(separator) \(agent)"
    }
}
