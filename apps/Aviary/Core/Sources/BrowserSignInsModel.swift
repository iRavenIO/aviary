import AviaryKit
import Foundation
import Observation

/// Settings > Browser: the sign-ins the agent's browser keeps on
/// this Mac, by scope and site, how long shared ones stay, and "Remove" for a scope or a site.
/// The list holds no cookie value and no password. The daemon is injected, so tests use a fake.
@MainActor @Observable
public final class BrowserSignInsModel {
    /// One site of a scope.
    public struct Site: Identifiable, Equatable, Sendable {
        public var scope: String
        public var site: String
        public var cookies: Int
        public var passwords: Int
        public var id: String { scope + " " + site }

        /// What is kept for the site: "3 cookies". Typed passwords are not kept.
        public var summary: String {
            var parts: [String] = []
            if cookies > 0 { parts.append("\(cookies) cookie" + (cookies == 1 ? "" : "s")) }
            return parts.isEmpty ? "Nothing" : parts.joined(separator: ", ")
        }
    }

    /// One scope with its sites.
    public struct Group: Identifiable, Equatable, Sendable {
        public var scope: String
        public var sites: [Site]
        public var lastUsed: Date?
        /// The project's folder, when the daemon knows it.
        public var folder: String?
        public var id: String { scope }
        public var title: String {
            if let name = folder.map({ ($0 as NSString).lastPathComponent }), !name.isEmpty,
                scope.hasPrefix("project-")
            {
                return "One project (" + name + ")"
            }
            return BrowserSignInsModel.title(scope: scope)
        }
        public var kind: String {
            BrowserSignInEntry(scope: scope, site: "", cookies: 0, passwords: 0).kind
        }
    }

    /// What the page says about what is and is not hidden from the VM.
    public nonisolated static let honestText =
        "Cookie values are kept on this Mac, encrypted, and the VM sees stand-in values. A "
        + "cookie value shorter than 8 characters, and what a page stores itself in the "
        + "browser profile, are not hidden from the VM. Passwords you type with secret typing "
        + "are used for that run only and not kept, so a later run asks for them again."

    public private(set) var groups: [Group] = []
    public private(set) var keep = BrowserKeepTimes()
    /// The page a new run's browser opens first; "" is a blank tab.
    public private(set) var startPage = BrowserStartPage.standard
    /// What the start page field says when it is not a valid page, else nil.
    public private(set) var startPageError: String?
    public private(set) var loadError: String?
    public private(set) var isWorking = false
    public private(set) var message: String?
    public private(set) var messageTone: ActionTone = .notice

    @ObservationIgnored private let client: (any BrowserSignInsClient)?

    public init(client: (any BrowserSignInsClient)?) {
        self.client = client
    }

    // MARK: Text

    /// The name of a scope as the person reads it.
    public nonisolated static func title(scope: String) -> String {
        if scope == "all" { return "All projects" }
        if scope.hasPrefix("project-") {
            return "One project (" + scope.dropFirst(8).prefix(8) + ")"
        }
        if scope.hasPrefix("run-") { return "One run (" + scope.dropFirst(4) + ")" }
        return scope
    }

    /// The choice of a time: "Until removed", "7 days", "30 days".
    public nonisolated static func keepText(_ days: Int?) -> String {
        days.map { "\($0) days" } ?? "Until removed"
    }

    /// The question before a whole scope goes.
    public nonisolated static func confirmText(scope: String) -> String {
        "Remove every sign-in of \(title(scope: scope).lowercased())? Cookies, passwords and the "
            + "saved browser profile go. Running runs stop using them at once: a page may still "
            + "look signed in, but the site no longer gets the sign-in. Runs must sign in again."
    }

    // MARK: Loading

    /// Reads the list and the times.
    public func refresh() async {
        await load(keep: nil)
    }

    /// The text shown under a start page that is not valid.
    public nonisolated static let startPageInvalid =
        "Type an address that starts with http:// or https://, or leave it empty for a blank tab."

    /// Saves the start page the person typed (trimmed). Only http and https are taken; empty
    /// means a blank tab. A new run opens it; a running one keeps its own.
    public func setStartPage(_ text: String) async {
        let page = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BrowserStartPage.isValid(page) else {
            startPageError = Self.startPageInvalid
            return
        }
        startPageError = nil
        guard !isWorking, page != startPage else { return }
        isWorking = true
        defer { isWorking = false }
        await load(keep: nil, startPage: page)
        if loadError == nil {
            say("Saved. New runs open this page first.", .success)
        } else {
            say(loadError ?? "", .failure)
        }
    }

    private func load(keep change: BrowserKeepTimes?, startPage page: String? = nil) async {
        guard let client else {
            loadError = "The daemon is not available."
            return
        }
        do {
            let reply = try await client.browserSignIns(
                BrowserSignInsRequest(keep: change, startPage: page))
            apply(reply)
            loadError = nil
        } catch {
            loadError = Self.describe(error)
        }
    }

    private func apply(_ reply: BrowserSignInsReply) {
        keep = reply.keep
        startPage = reply.startPage ?? BrowserStartPage.standard
        var byScope: [String: [BrowserSignInEntry]] = [:]
        for entry in reply.entries { byScope[entry.scope, default: []].append(entry) }
        groups = byScope.keys.sorted(by: Self.order).map { scope in
            let entries = byScope[scope] ?? []
            return Group(
                scope: scope,
                sites: entries.sorted { $0.site < $1.site }.map {
                    Site(scope: scope, site: $0.site, cookies: $0.cookies, passwords: $0.passwords)
                },
                lastUsed: entries.compactMap(\.lastUsed).max().map {
                    Date(timeIntervalSince1970: $0)
                },
                folder: entries.compactMap(\.folder).first)
        }
    }

    /// All projects first, then projects, then runs.
    private nonisolated static func order(_ a: String, _ b: String) -> Bool {
        func rank(_ s: String) -> Int { s == "all" ? 0 : (s.hasPrefix("project-") ? 1 : 2) }
        return (rank(a), a) < (rank(b), b)
    }

    // MARK: Changing

    /// Sets how long a kind of shared scope stays. `project` is true for the project scopes,
    /// false for "all projects".
    public func setKeep(days: Int?, project: Bool) async {
        guard !isWorking else { return }
        var next = keep
        if project { next.projectDays = days } else { next.allDays = days }
        guard next != keep else { return }
        isWorking = true
        defer { isWorking = false }
        await load(keep: next)
        if loadError == nil {
            say("Saved. Sign-ins past their time are removed.", .success)
        } else {
            say(loadError ?? "", .failure)
        }
    }

    /// Removes a whole scope, or one site of it.
    public func remove(scope: String, site: String? = nil) async {
        guard !isWorking, let client else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let reply = try await client.browserSignInsRemove(
                BrowserSignInsRemoveRequest(scope: scope, site: site))
            say(
                site.map { "Removed the sign-ins of \($0)." }
                    ?? "Removed the sign-ins of \(Self.title(scope: scope).lowercased()).",
                .success)
            _ = reply
        } catch {
            say(Self.describe(error), .failure)
        }
        await load(keep: nil)
    }

    private func say(_ text: String, _ tone: ActionTone) {
        message = text
        messageTone = tone
    }

    nonisolated static func describe(_ error: Error) -> String {
        if let error = error as? AviaryError { return error.message }
        return "\(error)"
    }
}
