import Foundation

/// Whole microseconds since the epoch, UTC. Every model timestamp that maps to a database
/// column uses this one representation (spec 11.5: "Microseconds, UTC"), so units cannot mix.
public typealias EpochMicroseconds = Int64

extension Date {
    /// The instant as whole microseconds since the epoch (rounded to the nearest microsecond).
    public var epochMicroseconds: EpochMicroseconds {
        EpochMicroseconds((timeIntervalSince1970 * 1_000_000).rounded())
    }

    public init(epochMicroseconds: EpochMicroseconds) {
        self.init(timeIntervalSince1970: Double(epochMicroseconds) / 1_000_000)
    }
}
