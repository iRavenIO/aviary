// aviary-schemagen: generates Swift from the configuration schemas in schemas/.
//
// Usage, from the repository root:
//
//   aviary-schemagen [--schemas DIR] [--types-out FILE] [--checks-out FILE]
//
// Defaults: --schemas schemas, --types-out
// shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift, --checks-out
// daemon/aviaryd/Config/Generated/SchemaChecks.swift. `make schemas` runs it into temporary
// files and compares; `make schemas-write` overwrites the checked-in files.
//
// Exit status: 0 on success, 1 on any error (an unsupported keyword, a bad $ref, a type the
// generator can't name), 2 on a usage error.
//
// Layout: SchemaJSON.swift and SchemaLoader.swift build the schema model of SchemaModel.swift;
// SwiftTypeEmitter.swift and SwiftNaming.swift turn the model into Swift types;
// SwiftCheckEmitter.swift turns the same model into the schema checks of spec 13.7.

import Foundation

struct Options {
    var schemas = "schemas"
    var typesOut = "shared/AviaryKit/Sources/AviaryKit/Generated/ConfigTypes.swift"
    var checksOut = "daemon/aviaryd/Config/Generated/SchemaChecks.swift"
}

func parseOptions(_ arguments: [String]) -> Options? {
    var options = Options()
    var rest = arguments[...]
    while let flag = rest.popFirst() {
        guard let value = rest.popFirst() else { return nil }
        switch flag {
        case "--schemas": options.schemas = value
        case "--types-out": options.typesOut = value
        case "--checks-out": options.checksOut = value
        default: return nil
        }
    }
    return options
}

func write(_ text: String, to path: String) throws(SchemaError) {
    let url = URL(fileURLWithPath: path)
    do {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    } catch {
        throw SchemaError("cannot write \(path): \(error.localizedDescription)")
    }
}

guard let options = parseOptions(Array(CommandLine.arguments.dropFirst())) else {
    FileHandle.standardError.write(
        Data(
            "usage: aviary-schemagen [--schemas DIR] [--types-out FILE] [--checks-out FILE]\n"
                .utf8))
    exit(2)
}

do {
    let schemas = try SchemaLoader.load(directory: URL(fileURLWithPath: options.schemas))
    let types = try SwiftTypeEmitter(schemas: schemas).emit()
    let checks = try SwiftCheckEmitter(schemas: schemas).emit()
    try write(types, to: options.typesOut)
    try write(checks, to: options.checksOut)
} catch {
    FileHandle.standardError.write(Data("aviary-schemagen: \(error)\n".utf8))
    exit(1)
}
