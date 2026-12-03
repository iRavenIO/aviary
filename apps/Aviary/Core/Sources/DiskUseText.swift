import AviaryKit
import Foundation

/// The words for a run's real disk use (rulings E85, E86). The real size is the run's private
/// bytes. It is a lower bound of what deleting the run gives back: blocks that only the run's own
/// copies share count as shared, so the text says "at least". Finder counts shared clones in
/// full, so it may show more.
public enum DiskUseText {
    /// The Info value of a run whose size the daemon has not measured.
    public static let notMeasured = "Not measured yet"
    /// The Info key and value of a run whose working copy was removed (ruling E90).
    public static let cleanedKey = "Cleaned up"
    public static let cleanedValue = "Working copy removed"

    /// The size for the run list row, or nil when the run has not been measured.
    public static func caption(_ run: RunSummary) -> String? {
        run.diskBytes.map(Formatting.byteSize)
    }

    /// The Info value: the private size as a lower bound, then the Finder size when it reads
    /// larger.
    public static func info(bytes: Int64?, apparent: Int64?) -> String {
        guard let bytes else { return notMeasured }
        let size = Formatting.byteSize(bytes)
        let atLeast = "At least \(size)"
        guard let apparent, apparent > bytes else { return atLeast }
        let finder = Formatting.byteSize(apparent)
        guard finder != size else { return atLeast }
        // Spec is silent: when under half of the space is shared, the text says "some files".
        let share = bytes < apparent / 2 ? "most" : "some"
        return "\(atLeast). Finder may show \(finder) because \(share) files are shared with your "
            + "project."
    }

    /// The Delete confirmation: the warning of ruling E80, then what deleting frees when the
    /// size is known. Without a size it is the warning alone.
    @MainActor public static func deleteMessage(bytes: Int64?) -> String {
        guard let bytes else { return AppModel.deleteConfirmation }
        return AppModel.deleteConfirmation
            + "\n\nDeleting frees at least \(Formatting.byteSize(bytes)). Space shared with other "
            + "sessions of this project is freed only when the last of them is deleted."
    }
}
