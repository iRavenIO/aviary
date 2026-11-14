import AviaryDesignSystem
import Foundation

// aviary-tokengen: writes apps/Aviary/DesignSystem/Colors.xcassets from the token table in
// Tokens.swift. With --check it writes nothing and exits 1 when the folder on disk differs
// from the table. Run from the repository root; --output <dir> names another catalogue.

let usage = "usage: aviary-tokengen [--check] [--output <Colors.xcassets folder>]"

var check = false
var output = "apps/Aviary/DesignSystem/Colors.xcassets"
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--check":
        check = true
    case "--output":
        guard let value = arguments.popFirst() else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(2)
        }
        output = value
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        FileHandle.standardError.write(Data("unknown argument \(argument)\n\(usage)\n".utf8))
        exit(2)
    }
}

/// Every file the catalogue must hold, by path relative to the catalogue folder.
var expected: [String: String] = ["Contents.json": Tokens.catalogJSON]
for token in Tokens.allColors {
    expected["\(token.name).colorset/Contents.json"] = Tokens.colorsetJSON(for: token)
}

let root = URL(fileURLWithPath: output, isDirectory: true)
let fileManager = FileManager.default

if check {
    var problems: [String] = []
    for (path, text) in expected.sorted(by: { $0.key < $1.key }) {
        let url = root.appendingPathComponent(path)
        guard let data = fileManager.contents(atPath: url.path) else {
            problems.append("missing \(path)")
            continue
        }
        if data != Data(text.utf8) { problems.append("differs \(path)") }
    }
    let entries = fileManager.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
    for entry in entries.sorted() where entry.hasSuffix("Contents.json") && expected[entry] == nil {
        problems.append("unexpected \(entry)")
    }
    if problems.isEmpty {
        print("Colors.xcassets matches the token table (\(Tokens.allColors.count) colours)")
        exit(0)
    }
    for problem in problems { FileHandle.standardError.write(Data((problem + "\n").utf8)) }
    FileHandle.standardError.write(Data("run aviary-tokengen to regenerate\n".utf8))
    exit(1)
}

do {
    // Remove colour sets that no longer exist in the table.
    if let entries = try? fileManager.contentsOfDirectory(atPath: root.path) {
        for entry in entries where entry.hasSuffix(".colorset") {
            if expected["\(entry)/Contents.json"] == nil {
                try fileManager.removeItem(at: root.appendingPathComponent(entry))
            }
        }
    }
    for (path, text) in expected.sorted(by: { $0.key < $1.key }) {
        let url = root.appendingPathComponent(path)
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }
    print("wrote \(Tokens.allColors.count) colour sets to \(output)")
} catch {
    FileHandle.standardError.write(Data("aviary-tokengen: \(error)\n".utf8))
    exit(1)
}
