/// The request schemas and decoders Aviary knows, and the floor that no agent definition and no
/// rules file can lower. The lists are fixed in the code, like those of
/// `SignInAllowed`.
public enum ModelSchemas {
    /// A request schema the gateway checks, and what the gateway does with it.
    public struct Schema: Sendable {
        public let name: String
        /// The decoder the gateway uses for it; nil when it only checks it.
        public let decoder: String?
    }

    private static let messages = "anthropic-messages"
    private static let countTokens = "anthropic-count-tokens"
    private static let responses = "openai-responses"
    private static let signIn = "openai-chatgpt"

    public static let known: [Schema] = [
        Schema(name: messages, decoder: messages),
        Schema(name: countTokens, decoder: nil),
        Schema(name: responses, decoder: responses),
        Schema(name: signIn, decoder: responses),
    ]

    /// A credential slot of the sign-ins Aviary knows. A definition that has a slot of this
    /// name, or for this host, names exactly this schema.
    public struct FixedSlot: Sendable {
        public let slot: String
        public let hosts: Set<String>
        public let schema: String
        /// Further schemas of the same API, for its other endpoints.
        public let also: [String]
        /// True when no rule at all, a person's too, may carry a slot of this destination
        /// without `schema`. A slot is of the destination when
        /// it has one of `hosts` or the name `slot`.
        public let everyRule: Bool
    }

    public static let fixedSlots: [FixedSlot] = [
        FixedSlot(
            slot: "anthropic", hosts: SignInAllowed.keychainToken.hosts,
            schema: messages, also: [countTokens],
            everyRule: false),
        FixedSlot(
            slot: "openai", hosts: ["api.openai.com"], schema: responses, also: [], everyRule: true),
        FixedSlot(
            slot: signIn, hosts: SignInAllowed.signInFileToken.hosts, schema: signIn,
            also: [], everyRule: true),
    ]

    /// The decoder of each schema that has one.
    public static let schemaDecoders: [String: String] = Dictionary(
        uniqueKeysWithValues: known.compactMap { schema in
            schema.decoder.map { (schema.name, $0) }
        })

    /// The slots that hold every rule to their schema.
    public static let credentialSchemas: [String: String] = Dictionary(
        uniqueKeysWithValues: fixedSlots.filter(\.everyRule).map { ($0.slot, $0.schema) })

    public static func isKnown(schema: String) -> Bool {
        known.contains { $0.name == schema }
    }

    /// The fixed slots a definition's slot falls under: by its hosts, which say where the secret
    /// goes, and by its name when none of its hosts is one of the list.
    public static func fixed(slot: String, hosts: [String]) -> [FixedSlot] {
        let names = Set(hosts.map { $0.lowercased() })
        let byHost = fixedSlots.filter { !$0.hosts.isDisjoint(with: names) }
        return byHost.isEmpty ? fixedSlots.filter { $0.slot == slot } : byHost
    }

    /// The names of the fixed slots whose floor every rule of this slot must hold to: by the
    /// slot's name and by each of its hosts, which say where the secret goes.
    public static func floors(slot: String, hosts: [String]) -> [String] {
        let names = Set(hosts.map { $0.lowercased() })
        return fixedSlots.filter {
            $0.everyRule && ($0.slot == slot || !$0.hosts.isDisjoint(with: names))
        }.map(\.slot)
    }

    /// The schemas a rule may carry for a slot whose schema is `schema`.
    public static func family(of schema: String) -> Set<String> {
        Set([schema] + (fixedSlots.first { $0.schema == schema }?.also ?? []))
    }

    /// True when the gateway can fold the traffic of `decoder`.
    public static func folds(decoder: String?) -> Bool {
        decoder == messages
    }
}
