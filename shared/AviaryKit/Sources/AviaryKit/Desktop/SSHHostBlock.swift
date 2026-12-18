import Foundation

/// The `Host` block of an Aviary run in an SSH configuration (desktop SSH plan, D4 and D8). The
/// command line `aviary ssh-config` and the app's Claude Desktop section build it here, so it
/// has one builder.
public enum SSHHostBlock {
    /// `text` as one word of an SSH configuration line, or nil when it cannot be made safe:
    /// a control character or one of `"` `\` `$` and the backtick would change what the line
    /// means. `%` is doubled, as `ssh` expands `%` in these options. The word is in double
    /// quotes when `quoted` or when it holds a space.
    public static func word(_ text: String, quoted: Bool) -> String? {
        let refused: Set<Character> = ["\"", "\\", "$", "`"]
        for scalar in text.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return nil
        }
        guard !text.isEmpty, !text.contains(where: { refused.contains($0) }) else { return nil }
        let escaped = text.replacingOccurrences(of: "%", with: "%%")
        return quoted || text.contains(" ") ? "\"" + escaped + "\"" : escaped
    }

    /// The block for the run `runId` (`desktop` for the Desktop run, whose host is `aviary`) as
    /// text without its last line break. Nil when `executable` or `keyPath` is not an absolute
    /// path that can be put in the configuration safely.
    public static func make(runId: String, isDesktop: Bool, executable: String, keyPath: String)
        -> String?
    {
        guard executable.hasPrefix("/"), let program = word(executable, quoted: true),
            keyPath.hasPrefix("/"), let identity = word(keyPath, quoted: false)
        else { return nil }
        let host = isDesktop ? "aviary" : "aviary-" + runId
        let lines = [
            isDesktop
                ? "# Aviary Desktop run. Host keys are not checked on purpose: the connection runs"
                : "# Aviary run \(runId). Host keys are not checked on purpose: the connection runs",
            "# over a private channel to Aviary's own virtual machine, and each run makes a new",
            "# host key.",
            "Host \(host)",
            "    HostName \(host)",
            "    User agent",
            "    IdentityFile \(identity)",
            "    IdentitiesOnly yes",
            "    StrictHostKeyChecking no",
            "    UserKnownHostsFile /dev/null",
            "    LogLevel ERROR",
            "    ForwardAgent no",
            "    ForwardX11 no",
            "    ClearAllForwardings yes",
            "    PermitLocalCommand no",
            "    IdentityAgent none",
            "    ConnectTimeout 120",
            "    ProxyCommand \(program) ssh-proxy \(runId)",
        ]
        return lines.joined(separator: "\n")
    }

    /// The program of the `ProxyCommand` line in `config` (the text of a block made here), or
    /// nil when there is no such line. Undoes `word`: the quotes and the doubled `%`.
    public static func proxyProgram(inConfig config: String) -> String? {
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("ProxyCommand ") else { continue }
            let rest = line.dropFirst("ProxyCommand ".count).drop(while: { $0 == " " })
            let word: Substring
            if rest.hasPrefix("\"") {
                let body = rest.dropFirst()
                guard let end = body.firstIndex(of: "\"") else { return nil }
                word = body[body.startIndex..<end]
            } else {
                word = rest.prefix(while: { $0 != " " })
            }
            return word.replacingOccurrences(of: "%%", with: "%")
        }
        return nil
    }
}
