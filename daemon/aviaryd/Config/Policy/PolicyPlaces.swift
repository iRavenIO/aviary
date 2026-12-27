import AviaryKit

/// A place a run can be in, for the keys that mean something in only one of them.
public enum PolicyPlace: String, Sendable, CaseIterable {
    /// This Mac.
    case mac
    /// A cluster. Nothing on a Mac asks for it yet.
    case cluster
}

extension ConfigKeyInfo {
    /// True when the key has a meaning in `place`. A key without the fact (one no policy may
    /// name) is said to have one, so nothing is reported about it.
    public func hasMeaning(in place: PolicyPlace) -> Bool {
        switch applies {
        case .both?, nil: return true
        case .mac?: return place == .mac
        case .cluster?: return place == .cluster
        }
    }
}

extension PolicyDocument {
    /// The forced keys that mean nothing in `place`, sorted by path. A place reports them, so an
    /// administrator does not take them for enforced. It is a report only:
    /// the fold keeps the values.
    public func forcedKeysWithoutMeaning(in place: PolicyPlace) -> [String] {
        var found: [String] = []
        func walk(_ node: ConfigNode, _ keys: [String]) {
            for entry in node.entries ?? [] {
                let path = keys + [entry.key]
                let info = Self.keyInfo(for: path)
                if let info, info.policyClass == .policy {
                    if !info.hasMeaning(in: place) {
                        found.append(KeyPath(path.map { .key($0) }).description)
                    }
                } else {
                    walk(entry.value, path)
                }
            }
        }
        walk(force, [])
        return found.sorted()
    }
}
