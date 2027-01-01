import AviaryKit
import Foundation

/// How the runs get a key of the person: the variable that holds its placeholder, and the projects
/// that may use it.
public struct KeyUse: Sendable, Equatable {
    public static let maximumVariableLength = 64
    public static let maximumProjects = 64

    public let variable: String
    /// The ids of the projects; nil for every project.
    public let projects: [String]?

    public init(variable: String, projects: [String]? = nil) throws {
        guard Self.isVariable(variable) else {
            throw AviaryError(
                .invalidState,
                message: "A variable has letters, digits and underscores, starts with no digit and "
                    + "has at most \(Self.maximumVariableLength) characters.")
        }
        guard !Self.isReserved(variable) else { throw Self.reserved(variable) }
        if let projects {
            guard !projects.isEmpty, projects.count <= Self.maximumProjects,
                Set(projects).count == projects.count,
                projects.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 })
            else {
                throw AviaryError(
                    .invalidState,
                    message: "A key names 1 to \(Self.maximumProjects) projects, each once.")
            }
        }
        self.variable = variable
        self.projects = projects
    }

    public static func reserved(_ variable: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The variable \(variable) is one the run needs itself. Choose another.")
    }

    public func includes(project: String) -> Bool { projects?.contains(project) ?? true }

    public func overlaps(_ other: KeyUse) -> Bool {
        guard let projects, let others = other.projects else { return true }
        return !Set(projects).isDisjoint(with: others)
    }

    static func isVariable(_ text: String) -> Bool {
        guard let first = text.utf8.first, text.utf8.count <= maximumVariableLength,
            !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first)
        else { return false }
        return text.utf8.allSatisfy {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: "_")
        }
    }

    /// The variables of the system and of the programs that load code by a variable. Those of an
    /// agent come from its definition, where the key is stored and where a run starts. Compared without regard to case, since the proxy variables have both forms.
    static func isReserved(_ variable: String) -> Bool {
        let name = variable.uppercased()
        return reserved.contains(name) || reservedPrefixes.contains(where: name.hasPrefix)
    }

    private static let reserved: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "PWD", "OLDPWD", "TERM", "TMPDIR", "LANG",
        "IFS", "ENV", "BASH_ENV", "EDITOR", "VISUAL", "PAGER", "DISPLAY", "HOSTNAME",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "NODE_OPTIONS",
        "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "PROMPT_COMMAND",
        "DOCKER_HOST",
    ]
    private static let reservedPrefixes = [
        "LC_", "LD_", "DYLD_", "GIT_", "SSH_", "SSL_", "XDG_", "PYTHON", "PERL5", "RUBY",
        "AVIARY_", "AV_",
    ]
}
