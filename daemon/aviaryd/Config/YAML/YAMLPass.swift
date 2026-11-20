import AviaryKit
import Foundation

/// Pass 1 of spec 13.7: "YAML 1.2 core schema, UTF-8, at most 1 MiB, no duplicate keys, no
/// custom tags", plus the refusal of anchors and aliases (plan question Q10).
///
/// The checks run in this order, and a failing step stops the pass, because the later steps
/// need what the earlier ones guarantee:
///
/// 1. size: at most `ConfigDocument.maximumFileBytes`;
/// 2. encoding: the bytes are UTF-8 (a leading UTF-8 byte order mark is allowed and skipped);
/// 3. the safety scan: no anchor or alias, and nesting no deeper than `maximumDepth`. This runs
///    on the text before Yams sees it, because Yams expands every alias while it composes and
///    hashes every mapping key, so a few hundred bytes of aliases used as keys take minutes;
/// 4. YAML syntax, through Yams;
/// 5. the tree: duplicate keys, tags other than the core schema's, keys that are not scalars,
///    integers and numbers that do not fit. Every problem of this step is reported, not only
///    the first.
///
/// Columns count Unicode scalars, as libyaml (inside Yams) does; lines are 1-based and counted
/// the way libyaml counts them (`\n`, `\r\n`, `\r`, U+0085, U+2028 and U+2029 each end a line).
public enum YAMLPass {
    /// What the pass gives: a whole document, or the reasons there is none. Never both.
    public enum Outcome: Sendable, Equatable {
        case document(ConfigDocument)
        case invalid([Diagnostic])

        /// The document, or `nil` when the file is invalid.
        public var document: ConfigDocument? {
            if case .document(let document) = self { return document }
            return nil
        }

        /// The diagnostics; empty when the file is valid.
        public var diagnostics: [Diagnostic] {
            if case .invalid(let diagnostics) = self { return diagnostics }
            return []
        }
    }

    /// The deepest nesting of mappings and sequences the pass accepts.
    ///
    /// Spec is silent: 13.7 sets no depth limit. Yams composes recursively, so a file of a few
    /// hundred kilobytes of `[` or `- - -` would overflow the stack of the thread that parses
    /// it. Configuration files of spec 13.2 nest about eight levels; 64 leaves ample room.
    public static let maximumDepth = 64

    /// Runs the pass on `data`, the exact bytes of the file at `fileURL`.
    public static func run(_ data: Data, fileURL: URL) -> Outcome {
        let file = fileURL.path
        if data.count > ConfigDocument.maximumFileBytes {
            // Spec is silent on where a size error points; the file as a whole is at 1:1.
            return .invalid([
                Diagnostic(
                    filePath: file, line: 1, column: 1, keyPath: "",
                    problem:
                        "the file is \(data.count) bytes, more than the limit of 1 MiB "
                        + "(\(ConfigDocument.maximumFileBytes) bytes)",
                    hint: "split the settings or remove what is not needed")
            ])
        }
        var bytes = [UInt8](data)
        if let offset = firstInvalidUTF8(bytes) {
            let (line, column) = position(ofByte: offset, in: bytes)
            return .invalid([
                Diagnostic(
                    filePath: file, line: line, column: column, keyPath: "",
                    problem:
                        "the file is not UTF-8 text (byte 0x"
                        + String(format: "%02X", bytes[offset]) + " at offset \(offset))",
                    hint: "save the file as UTF-8")
            ])
        }
        // Spec is silent on a byte order mark. YAML allows one; it is dropped so that columns on
        // the first line are not shifted by it. The hash still covers the bytes as written.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes.removeFirst(3)
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let findings = YAMLSafetyScan.scan(text)
        if !findings.isEmpty {
            return .invalid(findings.map { $0.diagnostic(file: file) })
        }
        switch YamsParser.buildTree(text: text, file: file) {
        case .success(let root):
            return .document(ConfigDocument(fileURL: fileURL, root: root, rawText: data))
        case .failure(let failure):
            return .invalid(failure.diagnostics)
        }
    }

    // MARK: Positions

    /// The offset of the first byte that does not belong to a well-formed UTF-8 sequence, or
    /// `nil` when every byte does. Overlong forms, surrogates and values above U+10FFFF count as
    /// ill-formed, as in the Unicode standard (table 3-7).
    static func firstInvalidUTF8(_ bytes: [UInt8]) -> Int? {
        var i = 0
        let n = bytes.count
        while i < n {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            let length: Int
            var low: UInt8 = 0x80
            var high: UInt8 = 0xBF
            switch b0 {
            case 0xC2...0xDF: length = 2
            case 0xE0:
                length = 3
                low = 0xA0
            case 0xE1...0xEC, 0xEE...0xEF: length = 3
            case 0xED:
                length = 3
                high = 0x9F
            case 0xF0:
                length = 4
                low = 0x90
            case 0xF1...0xF3: length = 4
            case 0xF4:
                length = 4
                high = 0x8F
            default: return i
            }
            guard i + length <= n else { return i }
            if bytes[i + 1] < low || bytes[i + 1] > high { return i }
            for k in 2..<length where bytes[i + k] < 0x80 || bytes[i + k] > 0xBF {
                return i
            }
            i += length
        }
        return nil
    }

    /// The 1-based line and column of the byte at `offset`, counting columns in Unicode scalars
    /// of the well-formed text before it.
    static func position(ofByte offset: Int, in bytes: [UInt8]) -> (line: Int, column: Int) {
        let prefix = String(decoding: bytes[0..<min(offset, bytes.count)], as: UTF8.self)
        return position(after: prefix.unicodeScalars)
    }

    /// The 1-based line and column just after `scalars`.
    static func position(after scalars: some Sequence<Unicode.Scalar>) -> (line: Int, column: Int) {
        var line = 1
        var column = 1
        var previous: Unicode.Scalar?
        for scalar in scalars {
            if isLineBreak(scalar) {
                // `\r\n` is one break.
                if !(scalar == "\n" && previous == "\r") {
                    line += 1
                }
                column = 1
            } else {
                column += 1
            }
            previous = scalar
        }
        return (line, column)
    }

    /// The line breaks of libyaml: LF, CR, NEL, LS and PS.
    static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0D, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }
}

/// A scan of the text for what must be refused before Yams composes it: anchors and aliases
/// (plan question Q10), and nesting deeper than `YAMLPass.maximumDepth`.
///
/// It follows libyaml's token rules closely enough to know where a node can start: outside
/// comments, quoted scalars, block scalars and plain scalars (with their continuation lines),
/// after `- `, `? `, `: `, and inside flow collections after `[`, `{` and `,`. An `&` or `*`
/// followed by an anchor name (libyaml's `[0-9A-Za-z_-]`) at such a place is an anchor or alias.
/// As in libyaml, a `#` where a token may start begins a comment even without a blank before
/// it (`[#`, `,#`, `"x"#`), and inside a flow collection `[` and `{` end a plain scalar.
///
/// It refuses `&` and `*` only where a token starts, never wherever they follow a blank:
/// `a &b *c`, `k: a, &b` and a continuation line starting with `*x` are valid plain scalars.
///
/// Where the scan can differ from libyaml: on text libyaml refuses at the point where they
/// differ (libyaml stops there, before it reads an alias that follows), and inside a block
/// scalar with an explicit indentation indicator (`|2`), whose more-indented lines it may read
/// as YAML, so a content line starting with `&name` is refused (it errs towards refusing). An
/// anchor the scan misses is still refused by the tree check after Yams.
struct YAMLSafetyScan {
    /// One thing the scan refuses.
    struct Finding: Equatable {
        enum Kind: Equatable {
            case anchor(String)
            case alias(String)
            case tooDeep
        }

        let line: Int
        let column: Int
        let kind: Kind

        func diagnostic(file: String) -> Diagnostic {
            switch kind {
            case .anchor(let name):
                return Diagnostic(
                    filePath: file, line: line, column: column, keyPath: "",
                    problem: "anchor \"&\(name)\" is not allowed; anchors and aliases are refused",
                    hint: "write the value out in full, or quote the text if it is a string")
            case .alias(let name):
                return Diagnostic(
                    filePath: file, line: line, column: column, keyPath: "",
                    problem: "alias \"*\(name)\" is not allowed; anchors and aliases are refused",
                    hint: "write the value out in full, or quote the text if it is a string")
            case .tooDeep:
                return Diagnostic(
                    filePath: file, line: line, column: column, keyPath: "",
                    problem:
                        "mappings and sequences nest deeper than \(YAMLPass.maximumDepth) levels",
                    hint: "flatten the structure")
            }
        }
    }

    private enum State {
        /// A node may start here.
        case nodeStart
        /// Inside a plain scalar.
        case plain
        /// Just after a quoted scalar or a flow collection.
        case afterToken
    }

    /// One line of the text: its scalars without the break, and its 1-based number.
    private struct Line {
        let number: Int
        let scalars: [Unicode.Scalar]
    }

    /// Every finding in `text`, in file order. Depth is reported once, where it is first passed.
    static func scan(_ text: String) -> [Finding] {
        var scanner = YAMLSafetyScan()
        for line in lines(of: text) {
            scanner.scanLine(line)
        }
        return scanner.findings
    }

    private var findings: [Finding] = []
    private var quote: Unicode.Scalar?
    private var flowDepth = 0
    /// Columns (0-based) of the open block collections, innermost last.
    private var blockIndents: [Int] = []
    private var reportedDepth = false
    /// Set while inside a block scalar: the column its parent structure starts at, and the
    /// indentation of its first non-blank line once seen.
    private var blockScalar: (parent: Int, content: Int?)?
    /// The state at the end of the previous line.
    private var carried: State = .nodeStart

    private static func lines(of text: String) -> [Line] {
        var out: [Line] = []
        var current: [Unicode.Scalar] = []
        var number = 1
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if YAMLPass.isLineBreak(scalar) {
                if scalar == "\n" && previous == "\r" {
                    previous = scalar
                    continue
                }
                out.append(Line(number: number, scalars: current))
                current = []
                number += 1
            } else {
                current.append(scalar)
            }
            previous = scalar
        }
        out.append(Line(number: number, scalars: current))
        return out
    }

    private static func isBlank(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" }

    private static func isFlowIndicator(_ c: Unicode.Scalar) -> Bool {
        c == "," || c == "[" || c == "]" || c == "{" || c == "}"
    }

    /// The characters libyaml accepts in an anchor name.
    private static func isAnchorCharacter(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "0"..."9", "a"..."z", "A"..."Z", "_", "-": return true
        default: return false
        }
    }

    private mutating func scanLine(_ line: Line) {
        let s = line.scalars
        let n = s.count
        let indent = s.prefix { $0 == " " }.count
        let blankLine = s.allSatisfy(Self.isBlank)

        var state: State = .nodeStart
        if quote == nil && flowDepth == 0, let block = blockScalar {
            if blankLine { return }
            if indent > block.parent && indent >= (block.content ?? indent) {
                if block.content == nil { blockScalar = (block.parent, indent) }
                return
            }
            blockScalar = nil
        }
        if quote == nil && carried == .plain {
            // A plain scalar continues on a line indented past its block collection, unless
            // the line is a comment or a document marker (libyaml's scan_plain_scalar).
            let startsComment = indent < n && s[indent] == "#"
            let blockIndent = blockIndents.last ?? -1
            if flowDepth > 0 || (indent > blockIndent && !startsComment && !isDocumentMarker(s)) {
                state = .plain
            }
        }
        carried = .nodeStart
        if quote == nil && flowDepth == 0 && state == .nodeStart && n > 0 && s[0] == "%" {
            return  // a directive
        }

        var tokenStart = indent
        var lastStructure = indent
        var i = 0
        while i < n {
            let c = s[i]
            if let q = quote {
                if q == "'" && c == "'" {
                    if i + 1 < n && s[i + 1] == "'" {
                        i += 2
                        continue
                    }
                    quote = nil
                    state = .afterToken
                } else if q == "\"" && c == "\\" {
                    i += 2
                    continue
                } else if q == "\"" && c == "\"" {
                    quote = nil
                    state = .afterToken
                }
                i += 1
                continue
            }
            let next: Unicode.Scalar? = i + 1 < n ? s[i + 1] : nil
            let nextIsBlank = next.map(Self.isBlank) ?? true
            switch state {
            case .nodeStart:
                if Self.isBlank(c) {
                    i += 1
                    continue
                }
                // A `#` where a token may start begins a comment, with or without a blank before
                // it (libyaml's scan_to_next_token): `[#`, `{#` and `,#` start comments too.
                if c == "#" {
                    carried = .nodeStart
                    return
                }
                if i == 0 && flowDepth == 0 && isDocumentMarker(s) {
                    i += 3
                    continue
                }
                if c == "&" || c == "*", let next, Self.isAnchorCharacter(next) {
                    var j = i + 1
                    while j < n && Self.isAnchorCharacter(s[j]) { j += 1 }
                    let name = String(String.UnicodeScalarView(s[(i + 1)..<j]))
                    findings.append(
                        Finding(
                            line: line.number, column: i + 1,
                            kind: c == "&" ? .anchor(name) : .alias(name)))
                    i = j
                    continue
                }
                if c == "!" {
                    // A tag: up to the next blank (or flow indicator inside a flow collection).
                    var j = i + 1
                    while j < n && !Self.isBlank(s[j])
                        && !(flowDepth > 0 && Self.isFlowIndicator(s[j]))
                    {
                        j += 1
                    }
                    i = j
                    continue
                }
                if c == "'" || c == "\"" {
                    quote = c
                    tokenStart = i
                    i += 1
                    continue
                }
                if c == "[" || c == "{" {
                    if flowDepth == 0 { tokenStart = i }
                    flowDepth += 1
                    checkDepth(line: line.number, column: i + 1)
                    i += 1
                    continue
                }
                if flowDepth > 0 && (c == "]" || c == "}") {
                    flowDepth -= 1
                    state = .afterToken
                    i += 1
                    continue
                }
                if flowDepth > 0 && c == "," {
                    i += 1
                    continue
                }
                if (c == "-" || c == "?") && nextIsBlank {
                    if flowDepth == 0 {
                        structure(at: i, line: line.number)
                        lastStructure = i
                    }
                    i += 1
                    continue
                }
                if c == ":" && (nextIsBlank || (flowDepth > 0 && Self.isFlowIndicator(next ?? " ")))
                {
                    i += 1
                    continue
                }
                if flowDepth == 0 && (c == "|" || c == ">") {
                    blockScalar = (lastStructure, nil)
                    carried = .nodeStart
                    return
                }
                tokenStart = i
                state = .plain
                i += 1
            case .plain, .afterToken:
                let endsKey =
                    c == ":"
                    && (nextIsBlank || state == .afterToken
                        || (flowDepth > 0 && Self.isFlowIndicator(next ?? " ")))
                if endsKey {
                    if flowDepth == 0 {
                        structure(at: tokenStart, line: line.number)
                        lastStructure = tokenStart
                    }
                    state = .nodeStart
                    i += 1
                    continue
                }
                // After a quoted scalar or a flow collection a token may start, so a `#` there
                // begins a comment at once. Inside a plain scalar it needs a blank or a line
                // break before it (libyaml's scan_plain_scalar), else it is text: `a#b`.
                if c == "#" && (state == .afterToken || i == 0 || Self.isBlank(s[i - 1])) {
                    carried = .afterToken
                    return
                }
                if flowDepth > 0 && c == "," {
                    state = .nodeStart
                } else if flowDepth > 0 && (c == "[" || c == "{") {
                    // In a flow collection these end a plain scalar and open a collection.
                    flowDepth += 1
                    checkDepth(line: line.number, column: i + 1)
                    state = .nodeStart
                } else if flowDepth > 0 && (c == "]" || c == "}") {
                    flowDepth -= 1
                    state = .afterToken
                } else if state == .afterToken && !Self.isBlank(c) {
                    state = .plain
                }
                i += 1
            }
        }
        carried = state == .plain ? .plain : .nodeStart
    }

    private func isDocumentMarker(_ s: [Unicode.Scalar]) -> Bool {
        guard s.count >= 3 else { return false }
        let three =
            s[0] == "-" && s[1] == "-" && s[2] == "-"
            || s[0] == "." && s[1] == "."
                && s[2] == "."
        return three && (s.count == 3 || Self.isBlank(s[3]))
    }

    /// A block mapping key or sequence entry starts at `column` (0-based): it closes every
    /// deeper block collection and opens one at `column` unless one is open there.
    private mutating func structure(at column: Int, line: Int) {
        while let last = blockIndents.last, last > column {
            blockIndents.removeLast()
        }
        if blockIndents.last != column {
            blockIndents.append(column)
        }
        checkDepth(line: line, column: column + 1)
    }

    private mutating func checkDepth(line: Int, column: Int) {
        guard !reportedDepth, blockIndents.count + flowDepth > YAMLPass.maximumDepth else {
            return
        }
        reportedDepth = true
        findings.append(Finding(line: line, column: column, kind: .tooDeep))
    }
}
