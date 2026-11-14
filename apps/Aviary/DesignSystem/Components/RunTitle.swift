import Foundation

/// The one place the separator of run titles lives (ruling Q12): "agent name, separator,
/// project name". The specification's mockups use an em dash; the ruling replaces it with a
/// middle dot. RunRow, SidebarRunItem and the menu bar popover read this constant.
public enum RunTitle {
    /// The separator character alone.
    public static let separator = "\u{00B7}"

    /// "Claude Code · dutch-learning".
    public static func title(agent: String, project: String) -> String {
        "\(agent) \(separator) \(project)"
    }
}
