import Foundation

/// What the person's own list of servers (`~/.ssh/known_hosts`) says about a name and a key.
public enum KnownServers {
    /// `same`, `other`, `elsewhere` or `unknown`, as `line` of av-remote takes it. `ssh-keygen` looks for the name, since it can be
    /// written there as a hash.
    public static func look(host: String, key: Data, home: String = NSHomeDirectory()) async
        -> String
    {
        let list = home + "/.ssh/known_hosts"
        let all = (try? String(contentsOfFile: list, encoding: .utf8)) ?? ""
        guard !host.isEmpty, !host.hasPrefix("-"), host.utf8.count <= 300, !all.isEmpty else {
            return judge(named: "", all: all, key: key)
        }
        let named = await Task.detached { () -> String in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-F", host, "-f", list]
            process.environment = [:]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "" }
            let data = (try? out.fileHandleForReading.readToEnd()) ?? nil
            process.waitUntilExit()
            return String(decoding: data ?? Data(), as: UTF8.self)
        }.value
        return judge(named: named, all: all, key: key)
    }

    /// Judges by the lines about the name, and by the whole list. A place can give any name to a server, so a key that the list
    /// has under another name is told: the sign-in could be for that one.
    static func judge(named: String, all: String, key: Data) -> String {
        func words(_ text: String) -> [[Substring]] {
            text.split(whereSeparator: \.isNewline)
                .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }) }
                .filter { !$0.isEmpty && !$0[0].hasPrefix("#") }
        }
        let own = key.base64EncodedString()
        var found = "unknown"
        for line in words(all) + words(named) where line.contains(where: { $0 == own }) {
            if line[0] == "@revoked" { return "other" }
            found = "elsewhere"
        }
        for line in words(named) where line.count >= 3 && !line[0].hasPrefix("@") {
            if line[2] == own { return "same" }
            if Data(base64Encoded: String(line[2])) != nil, line[1] == kind(of: key) {
                found = "other"
            }
        }
        return found
    }

    /// The name of the kind, which a public key begins with.
    public static func kind(of key: Data) -> String {
        let bytes = [UInt8](key)
        guard bytes.count >= 4 else { return "" }
        let length = bytes[..<4].reduce(0) { $0 << 8 | Int($1) }
        guard length <= bytes.count - 4 else { return "" }
        return String(decoding: bytes[4..<(4 + length)], as: UTF8.self)
    }
}
