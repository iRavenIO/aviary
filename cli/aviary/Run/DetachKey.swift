/// The detach key of an attached CLI terminal (wave 6, step 5b, F2): Ctrl-], as in telnet.
///
/// Why Ctrl-]: it is one key, the coding agents and shells in the guest do not bind it, and it is
/// the escape key people know from telnet. Ctrl-C stays the agent's (it is byte 0x03 and passes
/// through). A two-key sequence such as Ctrl-P Ctrl-Q would take Ctrl-P, which the agents and
/// shells use for "previous".
///
/// A terminal sends Ctrl-] as the byte 0x1D. When a program in the guest turns on an enhanced
/// keyboard mode (the kitty protocol or xterm's modifyOtherKeys), the terminal sends it as an
/// escape sequence instead, so those forms are recognised too. The guest sees none of them.
///
/// Pasted text is not scanned: the bytes between `ESC [200~` and `ESC [201~` (bracketed paste)
/// pass unchanged, so a 0x1D byte or the text of a key sequence in a paste does not detach and
/// does not cut the paste in half. The markers are followed across reads.
///
/// A trade-off: a lone ESC at the end of a read is sent at once, so the Escape key is never
/// delayed. If a read ends right after the ESC of an enhanced key form (`ESC` here, `[93;5u` in
/// the next read), that key is not recognised; the agent gets it as Ctrl-] and the session stays.
/// Terminals write a key in one go, so this is rare, and pressing the key again detaches.
struct DetachKeyScanner: Sendable, Equatable {
    /// The key's name as the CLI prints it.
    static let name = "Ctrl-]"
    /// The single byte of Ctrl-].
    static let byte: UInt8 = 0x1D
    /// Ctrl-] in the enhanced keyboard modes: kitty and fixterms (`CSI 93;5u`), kitty with event
    /// types (`CSI 93;5:1u`, a key press), and xterm modifyOtherKeys (`CSI 27;5;93~`).
    static let sequences: [[UInt8]] = [
        Array("\u{1B}[93;5u".utf8), Array("\u{1B}[93;5:1u".utf8), Array("\u{1B}[27;5;93~".utf8),
    ]
    /// The start and end markers of a bracketed paste.
    static let pasteStart = Array("\u{1B}[200~".utf8)
    static let pasteEnd = Array("\u{1B}[201~".utf8)

    /// What one read gives.
    enum Outcome: Sendable, Equatable {
        /// Send these bytes to the agent (possibly none, while the start of a sequence is held).
        case pass([UInt8])
        /// The key was pressed. Send `before` first; nothing after the key is sent.
        case detach(before: [UInt8])
    }

    /// The start of a possible sequence at the end of the last read, kept for the next read.
    private(set) var held: [UInt8] = []
    /// True between the start and the end marker of a bracketed paste.
    private(set) var inPaste = false
    /// How many bytes of the next paste marker (start, or end inside a paste) were passed last.
    private var markerMatched = 0

    var isHolding: Bool { !held.isEmpty }

    /// Scans `bytes`, the next read, after what was held. Every byte that is not part of the key
    /// is passed on unchanged and in order. Only a tail of at least two bytes (`ESC [` and more)
    /// that may still become a key sequence is held; a lone ESC at the end of a read is passed at
    /// once, so the Escape key is never delayed.
    mutating func feed(_ bytes: [UInt8]) -> Outcome {
        let data = held + bytes
        held = []
        var index = 0
        while index < data.count {
            let byte = data[index]
            if !inPaste {
                if byte == Self.byte { return .detach(before: Array(data[..<index])) }
                if byte == 0x1B {
                    let rest = data[index...]
                    if Self.sequences.contains(where: { rest.starts(with: $0) }) {
                        return .detach(before: Array(data[..<index]))
                    }
                    if rest.count >= 2,
                        Self.sequences.contains(where: {
                            rest.count < $0.count && $0.starts(with: rest)
                        })
                    {
                        held = Array(rest)
                        return .pass(Array(data[..<index]))
                    }
                }
            }
            track(byte)
            index += 1
        }
        return .pass(data)
    }

    /// The held bytes, given up: no more input came in time, or the input ended.
    mutating func flush() -> [UInt8] {
        defer { held = [] }
        for byte in held { track(byte) }
        return held
    }

    /// Follows the paste markers over the bytes that are passed on.
    private mutating func track(_ byte: UInt8) {
        let marker = inPaste ? Self.pasteEnd : Self.pasteStart
        if byte == marker[markerMatched] {
            markerMatched += 1
            if markerMatched == marker.count {
                inPaste.toggle()
                markerMatched = 0
            }
        } else {
            // ESC appears only first in a marker, so a mismatch restarts at ESC or at nothing.
            markerMatched = byte == 0x1B ? 1 : 0
        }
    }
}
