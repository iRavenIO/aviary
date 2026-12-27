import CryptoKit
import Foundation

/// Joins two later forms of one memory file by lines, from the form both began with
/// Works on bytes: the text is a guest's and need not be
/// UTF-8. Lines both sides left alone stand once. A place only one side changed takes that side. A
/// place both changed keeps both sides, one after the other, each under a line that names its run.
struct AgentStateLineJoin {
    /// The most cells of the comparison tables one save may fill. A guest chooses the texts, and
    /// the save holds the state's lock. Past it a file counts as changed in one piece, which drops
    /// nothing. 256 million is many thousand ordinary memory files.
    static let maxCells = 256_000_000
    /// The most cells of one table: its size in memory is twice this in bytes.
    static let maxTableCells = 16_000_000

    private var cellsLeft = Self.maxCells
    /// Past it a file counts as changed in one piece too.
    let deadline: ContinuousClock.Instant?

    /// Tests see here that each line is looked up by it.
    var keyOf: (Data) -> SHA256.Digest = Self.key

    init(deadline: ContinuousClock.Instant? = nil) { self.deadline = deadline }

    private typealias Line = Data.SubSequence

    /// What a line is looked up by. How much of a `Data` its own hash takes in is not promised, and
    /// a guest chooses the lines: with a part only, all could collide, each look-up a search.
    static func key(_ line: Data) -> SHA256.Digest { SHA256.hash(data: line) }

    /// `nowLabel` and `runLabel` are the lines put over each side of a place both changed.
    mutating func join(base: Data, now: Data, run: Data, nowLabel: String, runLabel: String) -> Data
    {
        var numbers: [SHA256.Digest: Int] = [:]
        func numbered(_ text: Data) -> (lines: [Line], ids: [Int]) {
            var lines = text.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            // The piece after the last line break is a line only when it holds something.
            if lines.last?.isEmpty == true { lines.removeLast() }
            let ids = lines.map { line in
                let key = keyOf(line)
                if let known = numbers[key] { return known }
                numbers[key] = numbers.count
                return numbers.count - 1
            }
            return (lines, ids)
        }
        let b = numbered(base)
        let n = numbered(now)
        let r = numbered(run)
        let toNow = matches(b.ids, n.ids)
        let toRun = matches(b.ids, r.ids)

        var out: [Line] = []
        var (bAt, nAt, rAt) = (0, 0, 0)
        func piece(bEnd: Int, nEnd: Int, rEnd: Int) {
            let bPart = b.ids[bAt..<bEnd]
            let nPart = n.ids[nAt..<nEnd]
            let rPart = r.ids[rAt..<rEnd]
            if nPart == bPart || nPart == rPart {
                out += r.lines[rAt..<rEnd]
            } else if rPart == bPart {
                out += n.lines[nAt..<nEnd]
            } else {
                // What both begin or end with stands once.
                let head = zip(nPart, rPart).prefix { $0 == $1 }.count
                let left = min(nPart.count, rPart.count) - head
                let tail = zip(nPart.reversed(), rPart.reversed()).prefix(left)
                    .prefix { $0 == $1 }.count
                let nOwn = (nAt + head)..<(nEnd - tail)
                let rOwn = (rAt + head)..<(rEnd - tail)
                out += r.lines[rAt..<(rAt + head)]
                if nOwn.isEmpty || rOwn.isEmpty {
                    out += n.lines[nOwn]
                    out += r.lines[rOwn]
                } else {
                    out.append(Data(nowLabel.utf8)[...])
                    out += n.lines[nOwn]
                    out.append(Data(runLabel.utf8)[...])
                    out += r.lines[rOwn]
                }
                out += r.lines[(rEnd - tail)..<rEnd]
            }
        }
        for index in b.ids.indices {
            guard let inNow = toNow[index], let inRun = toRun[index] else { continue }
            piece(bEnd: index, nEnd: inNow, rEnd: inRun)
            out.append(r.lines[inRun])
            (bAt, nAt, rAt) = (index + 1, inNow + 1, inRun + 1)
        }
        piece(bEnd: b.ids.count, nEnd: n.ids.count, rEnd: r.ids.count)

        var text = Data()
        text.reserveCapacity(now.count + run.count)
        for line in out {
            text.append(contentsOf: line)
            text.append(UInt8(ascii: "\n"))
        }
        // Without a line break at the end only when neither side had one.
        let breakByte = UInt8(ascii: "\n")
        if now.last != breakByte, run.last != breakByte, !text.isEmpty { text.removeLast() }
        return text
    }

    /// For each line of `a` its line in `b`, or nil: a longest common subsequence.
    private mutating func matches(_ a: [Int], _ b: [Int]) -> [Int?] {
        var out = [Int?](repeating: nil, count: a.count)
        let head = zip(a, b).prefix { $0 == $1 }.count
        for index in 0..<head { out[index] = index }
        let tail = zip(a.reversed(), b.reversed()).prefix(min(a.count, b.count) - head)
            .prefix { $0 == $1 }.count
        for step in 0..<tail { out[a.count - 1 - step] = b.count - 1 - step }
        let rows = a.count - head - tail
        let columns = b.count - head - tail
        guard rows > 0, columns > 0 else { return out }
        let width = columns + 1
        // At most 64 KiB on each side, so the counts fit 32 bits and the product 64.
        let cells = (rows + 1) * width
        guard cells <= Self.maxTableCells, cells <= cellsLeft,
            deadline.map({ ContinuousClock.now < $0 }) ?? true
        else { return out }
        cellsLeft -= cells
        // `table[i * width + j]`: the length of the longest common part of a[i...] and b[j...].
        // At most 4,000 on the shorter side of a table of 16 million, so 16 bits hold it.
        let table = [UInt16](unsafeUninitializedCapacity: cells) { cell, count in
            cell.initialize(repeating: 0)
            for i in stride(from: rows - 1, through: 0, by: -1) {
                for j in stride(from: columns - 1, through: 0, by: -1) {
                    cell[i * width + j] =
                        a[head + i] == b[head + j]
                        ? cell[(i + 1) * width + j + 1] + 1
                        : max(cell[(i + 1) * width + j], cell[i * width + j + 1])
                }
            }
            count = cells
        }
        var (i, j) = (0, 0)
        while i < rows, j < columns {
            if a[head + i] == b[head + j] {
                out[head + i] = head + j
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return out
    }
}
