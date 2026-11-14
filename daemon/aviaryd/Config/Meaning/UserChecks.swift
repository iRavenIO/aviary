import AviaryKit
import Foundation

/// `run.guest.user` is `agent`, `root`, or a user of the image (spec 13.7, 13.4): a name in
/// the file's `image.users` or in the users of the base definition `image.base` names.
///
/// Spec is silent on Global and Agent files, where the image is not known: a project chooses
/// it later in the fold. Those files are not checked here; the user is checked again when the
/// effective configuration of a run is validated as a whole (spec 13.3).
enum UserChecks {
    /// The users every image has (spec 13.4).
    static let builtInUsers = ["agent", "root"]

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        guard file.kind == "Project" else { return [] }
        var declared: [String] = []
        if let image = file.image {
            declared += (image.node["users"]?.sequence ?? []).compactMap { $0["name"]?.string }
            if image.node[image.baseKey] != nil {
                // An unknown base is reported by the image checks; its users can't be known.
                guard let base = ImageChecks.base(of: image, in: file) else { return [] }
                declared += base.users
            }
        }
        let allowed = Set(builtInUsers + declared)
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            let relative = KeyPath(keys: "guest", "user")
            guard let node = block.node.node(at: relative), let user = node.string,
                !allowed.contains(user)
            else { continue }
            var unique: [String] = []
            for name in declared where !unique.contains(name) { unique.append(name) }
            let hint =
                unique.isEmpty
                ? "use agent or root, or declare the user in image.users"
                : "use agent, root or a user of the image: \(unique.joined(separator: ", "))"
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: KeyPath(block.path.components + relative.components),
                    problem: "\(MeaningDiagnostic.quoted(user)) is not a user of the image",
                    hint: hint))
        }
        return out
    }
}
