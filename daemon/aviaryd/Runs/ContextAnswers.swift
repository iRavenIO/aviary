import AviaryImages
import AviaryKit
import Foundation

/// The daemon's checks of the guest's context answers and the text it makes of them (ruling S9
/// of the context plan). The decode already refuses an answer over a limit; these checks run
/// again on every answer, so the reply never rests on the decode alone. No error and no log line
/// holds anything from the guest.
public enum ContextAnswers {
    /// The error for an answer that fails a check.
    static var invalidAnswer: AviaryError {
        AviaryError(.invalidState, message: "The VM's answer about the agent's files is not valid.")
    }

    // MARK: Text

    /// The file's bytes as text: UTF-8 with U+FFFD for bad bytes, then every unsafe character
    /// (`isUnsafe`) replaced by U+FFFD. Newline and tab stay.
    public static func text(_ bytes: [UInt8]) -> String {
        clean(String(decoding: bytes, as: UTF8.self), keepLines: true)
    }

    /// A file name from the guest, with every unsafe character replaced by U+FFFD. Newline and
    /// tab are replaced too: a name is one line.
    public static func name(_ text: String) -> String {
        clean(text, keepLines: false)
    }

    /// Ruling S9: C0 and C1 control characters and DEL, the line and paragraph separators
    /// (U+2028, U+2029), and the bidi embeddings, overrides, isolates and marks (U+202A to
    /// U+202E, U+2066 to U+2069, U+200E, U+200F, U+061C). Spec is silent on DEL and on the
    /// three marks; they are replaced too, as they also change how text is shown. Also replaced
    /// (stage 3 review, L2): the invisible format characters U+200B to U+200D, U+2060 to
    /// U+2064, U+206A to U+206F, U+FEFF, U+FFF9 to U+FFFB, U+180E and the tag characters
    /// U+E0001 and U+E0020 to U+E007F, so two names that look the same cannot differ only in
    /// hidden characters. This also breaks emoji joined by U+200D; a name or text stays readable.
    public static func isUnsafe(_ scalar: Unicode.Scalar, keepLines: Bool) -> Bool {
        let value = scalar.value
        if value == 0x0A || value == 0x09 { return !keepLines }
        switch value {
        case 0x00...0x1F, 0x7F...0x9F: return true
        case 0x2028, 0x2029: return true
        case 0x202A...0x202E, 0x2066...0x2069: return true
        case 0x200E, 0x200F, 0x061C: return true
        case 0x200B...0x200D, 0x2060...0x2064, 0x206A...0x206F: return true
        case 0xFEFF, 0xFFF9...0xFFFB, 0x180E: return true
        case 0xE0001, 0xE0020...0xE007F: return true
        default: return false
        }
    }

    static func clean(_ text: String, keepLines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            out.append(isUnsafe(scalar, keepLines: keepLines) ? "\u{FFFD}" : scalar)
        }
        return String(out)
    }

    // MARK: Checks

    /// The listing of `entry` made from the guest's `contextListed`. Throws when the answer
    /// breaks a limit; a status other than `ok` is returned as that status.
    static func listing(
        _ entry: AgentContextFile, _ listed: ContextListed
    ) throws(AviaryError) -> ContextEntryListing {
        let status: ContextEntryStatus =
            switch listed.status {
            case .ok: .ok
            case .notFound: .notFound
            case .refused: .refused
            case .failed: .failed
            }
        guard listed.files.count <= GuestLimits.contextListFiles else { throw invalidAnswer }
        // A file entry lists the file itself, once.
        guard entry.folder || listed.files.count <= 1 else { throw invalidAnswer }
        guard status == .ok || listed.files.isEmpty else { throw invalidAnswer }
        var files: [ContextFileItem] = []
        files.reserveCapacity(listed.files.count)
        for file in listed.files {
            guard (0...GuestLimits.maxSafeInteger).contains(file.size),
                file.name.utf8.count <= GuestLimits.relativePathBytes
            else { throw invalidAnswer }
            // A file entry's one item has an empty name; a folder entry's items are named
            // (stage 3 review, L4). The guest checks this too; the daemon does not rest on it.
            guard entry.folder ? !file.name.isEmpty : file.name.isEmpty else {
                throw invalidAnswer
            }
            files.append(ContextFileItem(name: name(file.name), size: file.size))
        }
        return ContextEntryListing(
            id: entry.id, title: entry.title, base: entry.base == .home ? .home : .workspace,
            folder: entry.folder, status: status, files: files)
    }

    /// The reply made from the guest's `contextData`. Throws when the answer breaks a limit or
    /// its status is not `ok`. `truncated` is worked out here, not taken from the guest.
    static func file(_ answer: ContextData) throws(AviaryError) -> ContextFileReply {
        guard answer.data.count <= GuestLimits.contextDataBytes,
            (0...GuestLimits.maxSafeInteger).contains(answer.size)
        else { throw invalidAnswer }
        switch answer.status {
        case .ok: break
        case .notFound:
            throw AviaryError(.notFound, message: "The file is no longer in the VM.")
        case .refused:
            throw AviaryError(
                .invalidState,
                message: "The VM did not read the file: it is a link or not a regular file, "
                    + "or the agent cannot read it.")
        case .failed:
            throw AviaryError(.invalidState, message: "The VM could not read the file.")
        }
        guard answer.size >= answer.data.count else { throw invalidAnswer }
        return ContextFileReply(
            text: text(answer.data), size: answer.size,
            truncated: answer.data.count < answer.size)
    }
}
