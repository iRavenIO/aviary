import AviaryKit
import Foundation

/// The protected paths of a Direct mount run that the person allowed for a whole project
/// (shared folder plan, W4). Spec is silent: the list is a small JSON file of relative paths
/// beside the project's file, `<root>/projects/<id>/allowed-paths.json`, because the project
/// file's schema holds network rules only. The three fixed paths are never listed or removed.
public struct ProjectAllowedPaths: Sendable {
    /// The paths that can never be removed from a run's protected list (plan, section 3).
    public static let fixedPaths = [".git/hooks", ".git/config", ".claude"]

    /// The path of the list file for a project id, or nil when the id is not one folder name.
    private let fileFor: @Sendable (String) -> String?

    public init(fileFor: @escaping @Sendable (_ projectId: String) -> String?) {
        self.fileFor = fileFor
    }

    /// The paths allowed for `project`. A missing or unreadable file allows nothing.
    public func allowed(project: String) -> [String] {
        guard let file = fileFor(project),
            let data = FileManager.default.contents(atPath: file),
            let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list.filter { !Self.fixedPaths.contains($0) && AccessRequest.isValidPathTarget($0) }
    }

    /// Adds `path` to the list of `project`. The path is checked and must not be a fixed one.
    public func allow(path: String, project: String) throws(AviaryError) {
        guard AccessRequest.isValidPathTarget(path), !Self.fixedPaths.contains(path) else {
            throw AviaryError(.invalidState, message: "The path \(path) can't be allowed.")
        }
        guard let file = fileFor(project) else {
            throw AviaryError(.invalidState, message: "The project \(project) has no folder.")
        }
        var list = allowed(project: project)
        guard !list.contains(path) else { return }
        list.append(path)
        do {
            let data = try JSONEncoder().encode(list.sorted())
            try FileManager.default.createDirectory(
                atPath: (file as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: file), options: .atomic)
        } catch {
            throw AviaryError(.invalidState, message: "The allowed paths were not saved.")
        }
    }

    /// The paths a new Direct run sends: `all` minus the allowed ones, never minus a fixed one.
    public static func sent(all: [String], allowed: [String]) -> [String] {
        all.filter { fixedPaths.contains($0) || !allowed.contains($0) }
    }
}
