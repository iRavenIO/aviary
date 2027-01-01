import AviaryKit
import Foundation
import Observation

/// The Keys tab of Settings: the keys a person gives the runs. Each has a variable that holds a
/// placeholder in the VM, the hosts the key may go to and the projects that may use it. A key is
/// never read back.
@MainActor @Observable
public final class KeysModel {
    /// What the form holds, except the key itself.
    public struct Draft: Equatable, Sendable {
        /// The slot that is replaced; nil for a new key.
        public var slot: String?
        public var name = ""
        public var variable = ""
        /// Host names with commas, spaces or new lines between them.
        public var hosts = ""
        /// The header of a service that has one of its own, such as `x-api-key`; empty for the
        /// authorization field, which Git uses too.
        public var header = ""
        /// Nil for every project.
        public var projects: Set<String>?

        public init() {}

        init(_ key: CredentialSummary) {
            slot = key.slot
            name = key.label
            variable = key.variable ?? ""
            hosts = key.hosts.joined(separator: ", ")
            header = Self.hasOwnHeader(key) ? key.header : ""
            projects = key.projects.map(Set.init)
        }

        static func hasOwnHeader(_ key: CredentialSummary) -> Bool {
            key.kind == .header && key.header.lowercased() != "authorization"
        }

        var hostList: [String] {
            var seen: Set<String> = []
            return hosts.lowercased()
                .split { $0 == "," || $0.isWhitespace }
                .map { Self.host(String($0)) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
        }

        /// The host of a pasted address, such as `https://api.github.com/user`.
        private static func host(_ text: String) -> String {
            guard let scheme = text.range(of: "https://") else { return text }
            return String(text[scheme.upperBound...].prefix { $0 != "/" })
        }

        /// The name of the slot a new key gets: `My GitHub` gives `my-github`.
        static func slot(of name: String) -> String {
            let words = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            return String(words.joined(separator: "-").prefix(48))
        }
    }

    public private(set) var keys: [CredentialSummary] = []
    public private(set) var hasLoaded = false
    public var draft: Draft?
    /// The text of the key's field. Empty after every `save`.
    public var secret = ""
    /// The slot that waits for the one confirmation of a removal.
    public private(set) var pendingRemoval: String?
    public private(set) var isBusy = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "KeysModel") }
    }
    public private(set) var successText: String?
    /// Every slot, so that a new key does not take the name of a sign-in.
    @ObservationIgnored private var taken: Set<String> = []
    @ObservationIgnored private let client: (any CredentialsClient)?

    public init(client: (any CredentialsClient)?) { self.client = client }

    public var isAvailable: Bool { client != nil }

    public func refresh() async {
        guard let client else { return }
        do {
            let all = try await client.listCredentials()
            taken = Set(all.map(\.slot))
            keys = all.filter { $0.variable != nil }
            hasLoaded = true
        } catch {
            errorText = CredentialsModel.sentence(error, redacting: nil)
        }
    }

    public func add() { open(Draft()) }

    public func replace(_ key: CredentialSummary) { open(Draft(key)) }

    public func closeForm() {
        draft = nil
        secret = ""
        errorText = nil
    }

    private func open(_ next: Draft) {
        secret = ""
        errorText = nil
        successText = nil
        pendingRemoval = nil
        draft = next
    }

    /// What is missing in the form, or nil when it can be sent. The daemon checks the rest.
    static func problem(_ draft: Draft, secret: String, taken: Set<String>) -> String? {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || Draft.slot(of: name).isEmpty { return "Give the key a name." }
        if draft.slot == nil, taken.contains(Draft.slot(of: name)) {
            return "This name is in use. Choose another."
        }
        if draft.variable.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Name the variable, such as GITHUB_TOKEN."
        }
        if draft.hostList.isEmpty { return "Name at least one host." }
        if draft.projects?.isEmpty == true { return "Choose at least one project." }
        if secret.isEmpty { return "Type the key." }
        return nil
    }

    static func request(_ draft: Draft) -> SetCredentialRequest {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        let header = draft.header.trimmingCharacters(in: .whitespaces)
        return SetCredentialRequest(
            slot: draft.slot ?? Draft.slot(of: name), label: name, kind: .header,
            header: header.isEmpty ? "authorization" : header,
            format: header.isEmpty ? "Bearer {secret}" : nil, hosts: draft.hostList,
            variable: draft.variable.trimmingCharacters(in: .whitespaces),
            projects: draft.projects?.sorted())
    }

    public func save() async {
        guard let client, let draft, !isBusy else { return }
        let typed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        errorText = Self.problem(draft, secret: typed, taken: taken)
        guard errorText == nil else { return }
        var bytes = Data(typed.utf8)
        secret = ""
        isBusy = true
        defer {
            CredentialsModel.wipe(&bytes)
            isBusy = false
        }
        do {
            let stored = try await client.setCredential(Self.request(draft), secret: bytes)
            self.draft = nil
            await refresh()
            successText = "\(stored.label) is stored. New runs get it."
        } catch {
            errorText = CredentialsModel.sentence(error, redacting: typed)
        }
    }

    public func askRemove(_ slot: String) {
        closeForm()
        successText = nil
        pendingRemoval = slot
    }

    public func cancelRemove() { pendingRemoval = nil }

    public func confirmRemove() async {
        guard let client, let slot = pendingRemoval, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        pendingRemoval = nil
        do {
            _ = try await client.removeCredential(slot)
            await refresh()
            successText = "The key is removed. A run that holds it keeps it until it ends."
        } catch {
            errorText = CredentialsModel.sentence(error, redacting: nil)
        }
    }
}
