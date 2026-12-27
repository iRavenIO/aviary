// What a sign-in way of an agent definition may reach outside Aviary. The
// lists are fixed in the code, so a definition a person writes cannot widen them.

public enum SignInAllowed {
    /// Where the token of an allowed item of this Mac may go: exactly these hosts, in this
    /// header and in this format.
    public struct TokenDestination: Sendable, Equatable {
        public let hosts: Set<String>
        /// Compared without case.
        public let header: String
        public let format: String

        /// Whether a sign-in way with these values may use the item. One more host, another
        /// header or another format does not.
        public func allows(hosts: [String], header: String, format: String) -> Bool {
            Set(hosts) == self.hosts && header.lowercased() == self.header.lowercased()
                && format == self.format
        }
    }

    /// The token of the sign-in file of `AgentDefinition.allowedHostFiles`.
    public static let signInFileToken = TokenDestination(
        hosts: ["chatgpt.com"], header: "Authorization", format: "Bearer {secret}")

    /// The token of the Keychain item of `AgentDefinition.allowedHostKeychainItems`.
    public static let keychainToken = TokenDestination(
        hosts: ["api.anthropic.com"], header: "authorization", format: "Bearer {secret}")
}
