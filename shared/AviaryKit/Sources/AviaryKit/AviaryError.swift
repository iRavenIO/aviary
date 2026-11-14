import Foundation

/// The one error type of Aviary (spec 14.1, 15.7). Every thrown error is an `AviaryError`.
///
/// It carries a code, a user-facing message and, for `configInvalid` only, the diagnostics of
/// spec 13.7. Other codes never carry diagnostics: the initialisers and the decoder enforce it.
public struct AviaryError: Error, Codable, Sendable, Equatable, Hashable {
    /// The error codes of spec 14.1. Raw values are the specification's spellings.
    public enum Code: String, Codable, Sendable, CaseIterable, Hashable {
        case notFound
        case invalidState
        case capacity
        case imageMissing
        case imageBuildFailed
        case configInvalid
        case credentialMissing
        case shareRefused
        case conflict
        case `internal`
    }

    public let code: Code
    /// A message written for the person using Aviary, not for a log.
    public let message: String
    /// The diagnostics of spec 13.7. Empty for every code except `configInvalid`.
    public let diagnostics: [Diagnostic]

    /// An error without diagnostics. For `configInvalid`, prefer
    /// `AviaryError.configInvalid(_:message:)`, which carries the diagnostics.
    public init(_ code: Code, message: String) {
        self.code = code
        self.message = message
        self.diagnostics = []
    }

    private init(configInvalid diagnostics: [Diagnostic], message: String) {
        self.code = .configInvalid
        self.message = message
        self.diagnostics = diagnostics
    }

    /// A configuration error with the diagnostics that explain it. Without a message, one is
    /// written from the number of errors and warnings.
    public static func configInvalid(
        _ diagnostics: [Diagnostic],
        message: String? = nil
    ) -> AviaryError {
        AviaryError(
            configInvalid: diagnostics,
            message: message ?? defaultConfigMessage(diagnostics)
        )
    }

    private static func defaultConfigMessage(_ diagnostics: [Diagnostic]) -> String {
        let errors = diagnostics.filter { $0.severity == .error }.count
        let warnings = diagnostics.count - errors
        if errors == 0 && warnings == 0 {
            return "The configuration is not valid."
        }
        var parts: [String] = []
        if errors > 0 {
            parts.append(errors == 1 ? "1 error" : "\(errors) errors")
        }
        if warnings > 0 {
            parts.append(warnings == 1 ? "1 warning" : "\(warnings) warnings")
        }
        return "The configuration is not valid: \(parts.joined(separator: ", "))."
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case diagnostics
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let code = try container.decode(Code.self, forKey: .code)
        let message = try container.decode(String.self, forKey: .message)
        let diagnostics =
            try container.decodeIfPresent([Diagnostic].self, forKey: .diagnostics) ?? []
        if code != .configInvalid && !diagnostics.isEmpty {
            throw DecodingError.dataCorruptedError(
                forKey: .diagnostics,
                in: container,
                debugDescription: "only configInvalid carries diagnostics, not \(code.rawValue)"
            )
        }
        self.code = code
        self.message = message
        self.diagnostics = diagnostics
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
        if code == .configInvalid {
            try container.encode(diagnostics, forKey: .diagnostics)
        }
    }
}

extension AviaryError: LocalizedError {
    public var errorDescription: String? { message }
}

extension AviaryError: CustomStringConvertible {
    /// The message, followed by the rendered diagnostics one after another.
    public var description: String {
        guard !diagnostics.isEmpty else { return message }
        let rendered = diagnostics.map { $0.render() }
        return ([message] + rendered).joined(separator: "\n")
    }
}
