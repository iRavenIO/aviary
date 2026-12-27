import AviaryKit
import Foundation

/// A task text longer than one agent argument
/// becomes a home file; the agent's argument is then a short text that points to it.
///
/// The split is a pure function of the prompt text, decided once when the run is made, so the
/// argument and the file cannot disagree.
public struct PromptSplit: Equatable {
    /// The longest prompt that goes to the agent as it is (the guest's argument limit).
    static let inlineBytes = GuestLimits.argumentBytes
    /// The bytes of the prompt kept at the start of the short argument.
    static let headBytes = 600
    /// The task folder of the conversation whose first run is `task`, relative to the home
    /// folder. It is part of the saved agent state, so it comes back on resume.
    static func folder(task: String) -> String { ".aviary/task/\(task)" }
    /// The prompt file of run `run` in that folder. A later run of the conversation gets its
    /// own name, so the first prompt file stays.
    static func path(task: String, run: String) -> String {
        folder(task: task) + (task == run ? "/prompt.md" : "/prompt-\(run).md")
    }
    static let mode = "0600"

    /// The text that becomes the agent's prompt argument. At most `inlineBytes` bytes.
    let argument: String
    /// The whole prompt as UTF-8 bytes, or nil when the prompt goes as it is.
    let file: [UInt8]?
    /// The home file's path, relative to the home folder.
    let path: String

    /// The home file for the prompt, or nil when none is needed.
    var homeFile: RunHomeFile? {
        file.map { RunHomeFile(path: path, mode: Self.mode, data: $0) }
    }

    /// True when `text` holds no control character except tab, line feed and carriage return:
    /// the guest's rule for an argument, without its length bound.
    public static func acceptsCharacters(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            $0.value == 0x09 || $0.value == 0x0A || $0.value == 0x0D
                || !((0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value))
        }
    }

    static func make(_ text: String, task: String, run: String) -> PromptSplit {
        let path = path(task: task, run: run)
        let bytes = Array(text.utf8)
        guard bytes.count > inlineBytes else {
            return PromptSplit(argument: text, file: nil, path: path)
        }
        let breaks = text.reduce(0) { $1.isNewline ? $0 + 1 : $0 }
        let lines = breaks + (text.last?.isNewline == true ? 0 : 1)
        let head = headText(text, bytes: headBytes)
        let note =
            "[The full task text is in ~/\(path): \(bytes.count) bytes, \(lines) lines. "
            + "Read it before you start.]"
        return PromptSplit(argument: head + "\n\n" + note, file: bytes, path: path)
    }

    /// The longest start of `text` of at most `bytes` UTF-8 bytes, cut between characters.
    static func headText(_ text: String, bytes limit: Int) -> String {
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            let size = String(text[index]).utf8.count
            if used + size > limit { break }
            used += size
            end = text.index(after: index)
        }
        return String(text[text.startIndex..<end])
    }

    /// Why the prompt file does not fit beside the run's other home files, or nil when it does.
    /// The text names the prompt's size and the room left.
    static func refusal(
        file: RunHomeFile?, others: [RunHomeFile]
    ) -> String? {
        guard let file else { return nil }
        let used = others.reduce(0) { $0 + $1.data.count }
        // The guest adds its own `~/.claude.json` to the same limits: keep its bytes and one entry.
        let room = max(0, GuestLimits.homeFilesBytes - McpConfig.guestReserveBytes - used)
        if file.data.count > room {
            return "The prompt is \(file.data.count) bytes and goes to a file, but only "
                + "\(room) bytes are left beside the run's other files. Shorten the prompt."
        }
        if others.count + 2 > GuestLimits.homeFiles {
            return "The prompt goes to a file, but the run already has \(others.count) other "
                + "files and the guest keeps one entry of \(GuestLimits.homeFiles) free."
        }
        return nil
    }
}

/// The guest takes a bounded number and size of home files (`GuestLimits.homeFiles`,
/// `homeFilesBytes`) and adds one of its own. A run that would pass the limit is refused before
/// its files are sent, with a text that names them.
public enum HomeFileRoom {
    public static func refusal(_ files: [RunHomeFile]) -> String? {
        let bytes = files.reduce(0) { $0 + $1.data.count }
        let room = GuestLimits.homeFilesBytes - McpConfig.guestReserveBytes
        guard files.count > GuestLimits.homeFiles - 1 || bytes > room else { return nil }
        let list = files.sorted { ($0.data.count, $1.path) > ($1.data.count, $0.path) }
            .map { "~/\($0.path) (\($0.data.count) bytes)" }.joined(separator: ", ")
        return "The run would give the VM \(files.count) files of \(bytes) bytes; it takes "
            + "\(GuestLimits.homeFiles - 1) files of \(room) bytes. Files: \(list). Give the run "
            + "fewer MCP servers, turn shared memory off (features.memory) or shorten the prompt."
    }
}
