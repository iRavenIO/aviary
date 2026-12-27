import Foundation

/// The attributes of an event of kind `loss`: what was not stored,
/// how many records, the time they cover, and why. Exactly these five keys; no other, none
/// missing.
public enum LossEvent {
    /// The values of `what`: one per counter of the record sink, `unbound` for records
    /// that belong to no run, `batch` for a batch a crash left unknown, and `event` for an
    /// event written outside the sink that could not be written (P2-1).
    public static let whatValues: [String] = [
        "queue", "row", "blob", "capture", "drop-kinds", "unbound", "batch", "event",
    ]

    public static let keys: Set<String> = ["what", "count", "fromTs", "toTs", "reason"]

    /// The attributes of a loss event. `count` is at least 1 and `fromTs` is not after `toTs`
    /// (both microseconds).
    public static func attrs(
        what: String, count: Int, fromTs: EpochMicroseconds, toTs: EpochMicroseconds,
        reason: String
    ) -> RecordJSON {
        .object([
            "what": .string(what), "count": .int(Int64(count)), "fromTs": .int(Int64(fromTs)),
            "toTs": .int(Int64(toTs)), "reason": .string(reason),
        ])
    }

    /// Why `attrs` is not the attributes of a loss event, or nil when they are.
    public static func violation(attrs: RecordJSON?) -> String? {
        guard case .object(let members)? = attrs else { return "the attributes are missing" }
        let extra = Set(members.keys).subtracting(keys)
        if let name = extra.sorted().first { return "the key \"\(name)\" is not allowed" }
        if let name = keys.subtracting(members.keys).sorted().first {
            return "the key \"\(name)\" is missing"
        }
        guard case .string(let what)? = members["what"], whatValues.contains(what) else {
            return "\"what\" is not one of \(whatValues.joined(separator: ", "))"
        }
        guard case .int(let count)? = members["count"], count >= 1 else {
            return "\"count\" is not a whole number of at least 1"
        }
        guard case .int(let from)? = members["fromTs"], from >= 0,
            case .int(let to)? = members["toTs"], to >= from
        else { return "\"fromTs\" and \"toTs\" are not times in order" }
        guard case .string(let reason)? = members["reason"], !reason.isEmpty else {
            return "\"reason\" is not a text"
        }
        return nil
    }
}
