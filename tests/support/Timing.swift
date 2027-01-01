import Foundation

/// Whether the tests also check how long something took: only with `AVIARY_TIMING=1`, which the
/// workflow `timing` sets. A required test never depends on the speed of the machine.
public let checksTime = ProcessInfo.processInfo.environment["AVIARY_TIMING"] == "1"
