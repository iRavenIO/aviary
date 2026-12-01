import Foundation

/// Makes text from the daemon safe to print on the user's terminal. The daemon is not trusted
/// here: its banner, warnings and messages may carry text a VM chose.
enum SafeText {
    /// `text` without escape sequences, other control characters and bidirectional overrides.
    /// A line break stays when `keepNewlines` is true and becomes a space otherwise. A tab
    /// stays.
    /// Several lines, each cleaned on its own, so no line of the daemon's text can pass for a
    /// line the CLI wrote. Lines after the first start with `indent`.
    static func block(_ text: String, indent: String = "") -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.enumerated().map { index, line in
            (index == 0 ? "" : indent) + clean(String(line), keepNewlines: false)
        }.joined(separator: "\n")
    }

    static func clean(_ text: String, keepNewlines: Bool = true) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar.value {
            case 0x1B:
                index = skipSequence(scalars, from: index)
            case 0x0A:
                out.append(keepNewlines ? scalar : " ")
            case 0x09:
                out.append(scalar)
            case 0x00...0x1F, 0x7F, 0x80...0x9F, 0x202A...0x202E, 0x2066...0x2069:
                break
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// The index after the escape sequence that starts at `start` (the scalar after ESC).
    private static func skipSequence(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        guard start < scalars.count else { return start }
        var index = start
        switch scalars[index].value {
        case 0x5B:  // CSI: parameters, intermediates, then one final byte
            index += 1
            while index < scalars.count {
                let value = scalars[index].value
                if value >= 0x20 && value <= 0x3F {
                    index += 1
                } else {
                    if value >= 0x40 && value <= 0x7E { index += 1 }
                    break
                }
            }
            return index
        case 0x5D, 0x50, 0x58, 0x5E, 0x5F:  // OSC, DCS, SOS, PM, APC: up to BEL or ST
            index += 1
            while index < scalars.count {
                let value = scalars[index].value
                if value == 0x07 { return index + 1 }
                if value == 0x1B {
                    if index + 1 < scalars.count && scalars[index + 1].value == 0x5C {
                        return index + 2
                    }
                    return index
                }
                index += 1
            }
            return index
        default:  // a two-character escape
            return scalars[index].value >= 0x20 && scalars[index].value <= 0x7E
                ? index + 1 : index
        }
    }
}
