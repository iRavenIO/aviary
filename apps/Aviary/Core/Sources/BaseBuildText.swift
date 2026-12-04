import AviaryKit
import Foundation

/// The words the Images page and the Dashboard use for the base image and its build (ruling K2
/// of the wave 11 plan of M5). Both pages take them from here, so they say the same.
public enum BaseBuildText {
    /// The base image's state in words.
    public static func words(_ state: BaseImageState) -> String {
        switch state {
        case .missing: return "Not built"
        case .current: return "Up to date"
        case .outOfDate: return "Out of date"
        case .building: return "Building"
        }
    }

    /// The sentence shown while a build the app started by itself runs. `reason` is the state
    /// that made the app start it: missing or out of date.
    public static func automatic(_ reason: BaseImageState) -> String {
        switch reason {
        case .missing: return "Building by itself: the base image is missing."
        default: return "Building by itself: the base image is out of date."
        }
    }

    /// How a build ended, one sentence.
    public static func ended(_ build: BuildSummary) -> String {
        switch build.state {
        case .queued, .running: return "The build is running."
        case .succeeded: return "The last build finished."
        case .cancelled: return "The last build was cancelled."
        case .interrupted: return "The last build was interrupted."
        case .failed:
            if let step = build.failedStep, !step.isEmpty {
                return "The last build failed at the step \(step)."
            }
            return "The last build failed."
        }
    }

    /// A build log's bytes as lines: carriage returns end a line, terminal escape sequences and
    /// other control characters go (the daemon does not sanitise the log, amendment C7). Tabs
    /// stay.
    static func clean(_ line: String) -> String {
        var out = String.UnicodeScalarView()
        var scalars = line.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            if scalar == "\u{1B}" {
                // An escape sequence: ESC [ ... final byte, or ESC and one more character.
                guard let next = scalars.next() else { break }
                if next == "[" {
                    while let byte = scalars.next(), !(0x40...0x7E).contains(byte.value) {}
                }
                continue
            }
            if scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) {
                out.append(scalar)
            }
        }
        return String(out)
    }
}

/// Turns the pieces of a build log into whole lines (ruling K2): a piece can end inside a line,
/// so the rest waits for the next piece.
struct BuildLogLines {
    private var pending = Data()
    /// Whether the last line ended with a CR, so that an LF at the start of the next piece
    /// belongs to it.
    private var endedWithCR = false

    /// The whole lines in `bytes` after what is pending.
    mutating func add(_ bytes: Data) -> [String] {
        var bytes = bytes
        if endedWithCR, pending.isEmpty, bytes.first == 0x0A { bytes = Data(bytes.dropFirst()) }
        if !bytes.isEmpty { endedWithCR = false }
        pending.append(bytes)
        var lines: [String] = []
        while let index = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let line = pending[pending.startIndex..<index]
            var next = pending.index(after: index)
            // CR LF is one line end.
            if pending[index] == 0x0D {
                if next == pending.endIndex {
                    endedWithCR = true
                } else if pending[next] == 0x0A {
                    next = pending.index(after: next)
                }
            }
            lines.append(BaseBuildText.clean(String(decoding: line, as: UTF8.self)))
            pending = Data(pending[next...])
        }
        return lines
    }

    /// The last line when the log has ended without a line end.
    mutating func finish() -> String? {
        defer { pending = Data() }
        guard !pending.isEmpty else { return nil }
        return BaseBuildText.clean(String(decoding: pending, as: UTF8.self))
    }
}
