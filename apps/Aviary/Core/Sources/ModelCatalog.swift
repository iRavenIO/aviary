import Foundation

/// The models of the agent definitions the app ships: each agent's shown
/// name, the prices of its models and the beginning of its model ids. The app holds no list of
/// its own. A model that no definition lists has no price; none is guessed.
public struct ModelCatalog: Sendable {
    public struct Price: Sendable, Equatable {
        public let input: Double
        public let cacheWrite: Double
        public let cacheRead: Double
        public let output: Double
    }

    struct Entry: Sendable {
        let price: Price
        /// The price of a request whose prompt is longer than `longFrom` tokens.
        let longFrom: Int64?
        let long: Price?
    }

    /// The shown name of each agent by its id.
    private(set) var names: [String: String] = [:]
    private(set) var entries: [String: Entry] = [:]
    /// A short model name of the agent's own command and the id it stands for.
    private(set) var aliases: [String: String] = [:]
    private(set) var idPrefixes: [String] = []
    /// The day the newest list of prices was read, as the definitions write it.
    private(set) var pricesReadOn = ""

    /// The catalog of the definitions in `folder`. A file that cannot be read adds nothing.
    public static func load(folder: URL) -> ModelCatalog {
        var catalog = ModelCatalog()
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            catalog.add(top)
        }
        return catalog
    }

    private mutating func add(_ definition: [String: Any]) {
        if let id = definition["id"] as? String, let name = definition["name"] as? String {
            names[id] = name
        }
        guard let models = definition["models"] as? [String: Any] else { return }
        if let prefix = models["idPrefix"] as? String { idPrefixes.append(prefix) }
        if let read = models["pricesReadOn"] as? String { pricesReadOn = read }
        for row in models["prices"] as? [[String: Any]] ?? [] {
            func price(_ keys: [String]) -> Price? {
                let values = keys.compactMap { (row[$0] as? NSNumber)?.doubleValue }
                guard values.count == 4 else { return nil }
                return Price(
                    input: values[0], cacheWrite: values[1], cacheRead: values[2],
                    output: values[3])
            }
            guard let base = price(["input", "cacheWrite", "cacheRead", "output"]),
                let ids = row["ids"] as? [String]
            else { continue }
            let entry = Entry(
                price: base, longFrom: (row["longFrom"] as? NSNumber)?.int64Value,
                long: price(["longInput", "longCacheWrite", "longCacheRead", "longOutput"]))
            for id in ids { entries[id] = entry }
            if let alias = row["alias"] as? String, let first = ids.first {
                aliases[alias] = first
            }
        }
    }

    /// The definitions of this process: those in the app's bundle. A debug build outside a
    /// bundle, as the tests are, reads those of the source tree.
    public static let shared: ModelCatalog = {
        if let folder = Bundle.main.resourceURL?.appendingPathComponent("agents"),
            FileManager.default.fileExists(atPath: folder.path)
        {
            return load(folder: folder)
        }
        #if DEBUG
            return load(
                folder: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                    .appendingPathComponent("../../Resources/agents").standardizedFileURL)
        #else
            return ModelCatalog()
        #endif
    }()
}
