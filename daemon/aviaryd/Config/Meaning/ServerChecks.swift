import AviaryKit

/// `server.address` is an https address of a server (ADR 0015).
enum ServerChecks {
    static func check(_ file: MeaningFile) -> [Diagnostic] {
        let path = KeyPath(keys: "server", "address")
        guard let node = file.root.node(at: path), let text = node.string,
            ServerPolicyJudge.address(text) == nil
        else { return [] }
        return [
            MeaningDiagnostic.make(
                at: node.mark, path: path,
                problem: "\(MeaningDiagnostic.quoted(text)) is not an https address of a server",
                hint: "write an address such as https://aviary.example.com")
        ]
    }
}
