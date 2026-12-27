import AviaryKit
import Foundation

/// Finds the project a folder belongs to: the Project file whose `project.path`
/// equals the folder, or else the one recording the folder's nearest ancestor.
///
/// A project is found only by the path its file records. A moved folder is
/// not handled: a folder whose project was recorded at another path is not found. A Project
/// file that passed the YAML pass counts even when a later pass failed, so its errors block
/// that project's runs instead of the folder running as if it had no project.
public enum ProjectLookup {
    /// The Project file for `folder` (absolute, or starting with `~`), or `nil` when no
    /// recorded project path is the folder or one of its ancestors.
    // Spec is silent on two Project files recording the same path; the first by project id is
    // taken, so the answer does not depend on the order the folder lists them.
    public static func find(
        folder: String, in projects: [LoadedFile], homeDirectory: String
    ) -> LoadedFile? {
        guard let target = MeaningPaths.normalize(folder, homeDirectory: homeDirectory) else {
            return nil
        }
        var best: (file: LoadedFile, length: Int)?
        for file in projects.sorted(by: { ($0.projectID ?? "") < ($1.projectID ?? "") }) {
            guard let recorded = file.recordedProjectPath,
                MeaningPaths.isInside(target, folder: recorded)
            else { continue }
            if best == nil || recorded.count > best?.length ?? 0 {
                best = (file, recorded.count)
            }
        }
        return best?.file
    }

    /// The Project file for `folder` in `snapshot`.
    public static func find(folder: String, in snapshot: ConfigSnapshot) -> LoadedFile? {
        find(folder: folder, in: snapshot.projects, homeDirectory: snapshot.homeDirectory)
    }
}
