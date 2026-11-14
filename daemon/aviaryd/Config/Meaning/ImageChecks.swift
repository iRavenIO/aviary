import AviaryKit
import Foundation

/// The image checks of spec 13.7: `image.base` exists and matches `image.os`;
/// `image.files.from` is not inside any project; every `sha256` is 64 hex characters.
///
/// In a BaseImage file the same checks apply to its top-level `from`, `os` and `files`.
/// Spec is silent on checking a BaseImage file's `from`; it names a base definition exactly as
/// `image.base` does (spec 13.2), so it is held to the same rule.
enum ImageChecks {
    /// The OS of an image section that does not write one (spec 13.4 default of `image.os`).
    static let defaultOS = "linux"

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        if let image = file.image {
            out += checkBase(image, file: file)
            out += checkFiles(image, file: file)
        }
        out += checkHashes(file.root)
        return out
    }

    /// The base definition an image section names, if it names a known one.
    static func base(of image: MeaningFile.ImageSection, in file: MeaningFile) -> BaseDefinition? {
        guard let name = image.node[image.baseKey]?.string else { return nil }
        return file.context.baseDefinitions.first { $0.name == name }
    }

    private static func checkBase(_ image: MeaningFile.ImageSection, file: MeaningFile)
        -> [Diagnostic]
    {
        guard let entry = image.node.entry(image.baseKey), let name = entry.value.string else {
            return []
        }
        let path = image.path.appending(key: image.baseKey)
        let osPath = image.path.appending(key: "os")
        let known = file.context.baseDefinitions
        guard let base = known.first(where: { $0.name == name }) else {
            let names = known.map(\.name).sorted()
            let hint =
                names.isEmpty
                ? "add a BaseImage file of that name, or remove \(path)"
                : "use one of \(names.joined(separator: ", ")), or add a BaseImage file of that name"
            return [
                MeaningDiagnostic.make(
                    at: entry.value.mark, path: path,
                    problem: "\(MeaningDiagnostic.quoted(name)) is not a known base definition",
                    hint: hint)
            ]
        }
        let osNode = image.node["os"]
        let os = osNode?.string ?? defaultOS
        guard base.os != os else { return [] }
        let problem: String
        if osNode?.string != nil {
            problem =
                "\(MeaningDiagnostic.quoted(name)) is a \(base.os) base, but \(osPath) is \(os)"
        } else {
            problem =
                "\(MeaningDiagnostic.quoted(name)) is a \(base.os) base, "
                + "but \(osPath) is \(os) when not written"
        }
        let matching = known.filter { $0.os == os }.map(\.name).sorted()
        var hint = "set \(osPath) to \(base.os)"
        if !matching.isEmpty {
            hint += ", or use a \(os) base: \(matching.joined(separator: ", "))"
        }
        return [
            MeaningDiagnostic.make(
                at: entry.value.mark, path: path, problem: problem, hint: hint,
                related: osNode?.string != nil ? osNode?.mark : nil)
        ]
    }

    /// `files[].from` must not be inside any project: the known projects and the file's own
    /// `project.path`. The comparison is lexical after `~` expansion; spec is silent on links,
    /// which the build resolves when it copies.
    private static func checkFiles(_ image: MeaningFile.ImageSection, file: MeaningFile)
        -> [Diagnostic]
    {
        guard let items = image.node["files"]?.sequence else { return [] }
        let home = file.context.homeDirectory
        var projects = file.context.projectPaths.compactMap {
            MeaningPaths.normalize($0, homeDirectory: home)
        }
        if let own = file.ownProjectPath, !projects.contains(own) {
            projects.append(own)
        }
        var out: [Diagnostic] = []
        for (index, item) in items.enumerated() {
            guard let fromNode = item["from"], let text = fromNode.string,
                let from = MeaningPaths.normalize(text, homeDirectory: home),
                let project = projects.first(where: { MeaningPaths.isInside(from, folder: $0) })
            else { continue }
            let path = image.path.appending(key: "files").appending(index: index).appending(
                key: "from")
            out.append(
                MeaningDiagnostic.make(
                    at: fromNode.mark, path: path,
                    problem:
                        "\(MeaningDiagnostic.quoted(text)) is inside the project at \(project)",
                    hint:
                        "keep files for the image outside every project, "
                        + "for example in ~/.aviary/projects/<project-id>/"))
        }
        return out
    }

    /// Every value of a key named `sha256`, anywhere in the file, is 64 hex characters.
    private static func checkHashes(_ root: ConfigNode) -> [Diagnostic] {
        var out: [Diagnostic] = []
        root.walk { path, located in
            guard case .key("sha256") = path.components.last else { return }
            let node = located.node
            if let text = node.string, isSHA256(text) { return }
            let shown = node.string.map(MeaningDiagnostic.quoted) ?? node.typeDescription
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: path,
                    problem: "\(shown) is not 64 hexadecimal characters",
                    hint: "write the SHA-256 as 64 hexadecimal characters"))
        }
        return out
    }

    /// True for exactly 64 characters `0-9`, `a-f`, `A-F`. Spec 13.7 says "64 hex
    /// characters" and does not fix the case, so both cases are accepted, as in the schema.
    static func isSHA256(_ text: String) -> Bool {
        text.utf8.count == 64
            && text.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
                    || ($0 >= 0x41 && $0 <= 0x46)
            }
    }
}
