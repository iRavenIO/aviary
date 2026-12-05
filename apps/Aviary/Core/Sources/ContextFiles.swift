import AviaryKit
import Foundation
import Observation

// The agent's context files in the Context tab (protocol 22, rulings S6, S7, S9 of
// `context-plan.md`). Nothing loads by itself: the list and each file are read only when the
// person asks. The text of a file is untrusted: the views show it as plain text only.

/// The two daemon calls of the files group. `LiveDaemonClient` conforms; tests use a fake.
public protocol ContextFilesClient: Sendable {
    func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply
    func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply
}

extension LiveDaemonClient: ContextFilesClient {}

/// Where the list of files stands.
public enum ContextFilesState: Sendable, Equatable {
    case idle
    case loading
    case loaded([ContextEntryListing])
    /// The daemon's own error text, as it came.
    case failed(String)
}

/// One opened file: what the sheet shows.
public struct OpenedContextFile: Sendable, Equatable {
    public let title: String
    public let name: String
    public let text: String
    public let size: Int
    public let truncated: Bool

    public init(title: String, name: String, text: String, size: Int, truncated: Bool) {
        self.title = title
        self.name = name
        self.text = text
        self.size = size
        self.truncated = truncated
    }
}

/// The words of the files group.
public enum ContextFilesText {
    public static let group = "Files of the agent"
    public static let load = "Load"
    public static let reload = "Reload"
    public static let loading = "Reading the list of files."
    public static let noEntries = "The agent's definition names no context files."
    public static let noFiles = "No files."
    public static let close = "Close"
    public static let failed = "The daemon could not be asked for the files."
    public static let readFailed = "The daemon could not be asked for the file."
    public static let hint =
        "Reads the files the agent's definition names, out of the running VM, when you ask."

    /// A plain word for an entry that was not listed.
    public static func word(_ status: ContextEntryStatus) -> String? {
        switch status {
        case .ok: nil
        case .notFound: "not there"
        case .refused: "refused"
        case .failed: "failed"
        }
    }

    /// "Showing the first 262144 of 900000 bytes".
    public static func truncated(shown: Int, of size: Int) -> String {
        "Showing the first \(shown) of \(size) bytes"
    }
}

/// The files of one run. One list and one opened file at a time; a reply for an older request
/// is dropped.
@MainActor @Observable
public final class ContextFilesModel {
    public let runId: String
    @ObservationIgnored private let client: any ContextFilesClient
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var openGeneration = 0

    public private(set) var state: ContextFilesState = .idle
    /// The file the sheet shows; nil when none is open.
    public private(set) var opened: OpenedContextFile?
    /// The daemon's error text when a file could not be read; shown in the sheet.
    public private(set) var openError: String?
    public private(set) var opening = false

    public init(runId: String, client: any ContextFilesClient) {
        self.runId = runId
        self.client = client
    }

    /// True while the sheet should show.
    public var sheetShown: Bool { opened != nil || openError != nil }

    /// Reads the list. Called only by the person's action.
    public func load() async {
        listGeneration += 1
        let mine = listGeneration
        state = .loading
        do {
            let reply = try await client.contextFiles(ContextFilesRequest(runId: runId))
            guard mine == listGeneration else { return }
            state = .loaded(reply.entries)
        } catch {
            guard mine == listGeneration else { return }
            state = .failed(Self.message(error, fallback: ContextFilesText.failed))
        }
    }

    /// Reads file `index` of `entry`. Called only by the person's action.
    public func open(entry: ContextEntryListing, index: Int) async {
        guard entry.files.indices.contains(index) else { return }
        openGeneration += 1
        let mine = openGeneration
        opening = true
        opened = nil
        openError = nil
        let name = entry.files[index].name
        do {
            let reply = try await client.readContextFile(
                ContextFileRequest(runId: runId, entry: entry.id, index: index))
            guard mine == openGeneration else { return }
            opening = false
            opened = OpenedContextFile(
                title: entry.title, name: name.isEmpty ? entry.title : name, text: reply.text,
                size: reply.size, truncated: reply.truncated)
        } catch {
            guard mine == openGeneration else { return }
            opening = false
            openError = Self.message(error, fallback: ContextFilesText.readFailed)
        }
    }

    /// Closes the sheet; a reply still on its way is dropped.
    public func close() {
        openGeneration += 1
        opening = false
        opened = nil
        openError = nil
    }

    private static func message(_ error: Error, fallback: String) -> String {
        if let e = error as? AviaryError, !e.message.isEmpty { return e.message }
        return fallback
    }
}
