import AviaryKit
import GRDB

// The `sift_sums` table of migration 19. The sums of Sift's reports
// of one run, per rule. Every number comes from the agent's side of the run's VM: it is checked
// again here, never trusted for anything but its display, and never written to the chain.

/// The sums of one rule in one run. Every number saturates at `SiftRuleSum.cap` instead of
/// overflowing.
public struct SiftRuleSum: Sendable, Equatable, Hashable {
    public var rule: String
    public var calls: Int
    public var bytesIn: Int
    public var bytesOut: Int
    public var linesLeftOut: Int

    /// The largest number a sum holds: the largest integer JSON carries exactly.
    public static let cap = 9_007_199_254_740_991

    public init(rule: String, calls: Int, bytesIn: Int, bytesOut: Int, linesLeftOut: Int) {
        self.rule = rule
        self.calls = calls
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.linesLeftOut = linesLeftOut
    }

    /// The sum of a checked report, or nil when it breaks a bound of `GuestSiftReport` or names a
    /// rule off `SiftRuleList`. The frame decoder checked it already; this check stays so no
    /// path can store an unchecked value.
    public init?(report: GuestSiftReport) {
        guard SiftRuleList.contains(report.rule),
            (1...GuestSiftReport.maxCalls).contains(report.calls),
            (0...(report.calls * GuestSiftReport.bytesPerCall)).contains(report.bytesIn),
            (0...report.bytesIn).contains(report.bytesOut),
            (0...(report.calls * GuestSiftReport.linesPerCall)).contains(report.linesLeftOut)
        else { return nil }
        self.init(
            rule: report.rule, calls: report.calls, bytesIn: report.bytesIn,
            bytesOut: report.bytesOut, linesLeftOut: report.linesLeftOut)
    }

    /// Whether every number is inside its bounds and the rule is on the list.
    public var isValid: Bool {
        SiftRuleList.contains(rule) && (0...Self.cap).contains(calls)
            && (0...Self.cap).contains(bytesIn) && (0...bytesIn).contains(bytesOut)
            && (0...Self.cap).contains(linesLeftOut)
    }

    /// `self` plus `other`, saturating at `cap`; bytes out never above bytes in.
    public func adding(_ other: SiftRuleSum) -> SiftRuleSum {
        func add(_ a: Int, _ b: Int) -> Int { a > Self.cap - b ? Self.cap : a + b }
        let bytesIn = add(self.bytesIn, other.bytesIn)
        return SiftRuleSum(
            rule: rule, calls: add(calls, other.calls), bytesIn: bytesIn,
            bytesOut: min(add(bytesOut, other.bytesOut), bytesIn),
            linesLeftOut: add(linesLeftOut, other.linesLeftOut))
    }
}

extension Database {
    /// Adds `sums` to the stored sums of run `id`, in the caller's transaction. A sum that is
    /// not valid is skipped. The stored numbers saturate at `SiftRuleSum.cap`.
    public func addSiftSums(runId id: RunID, _ sums: [SiftRuleSum]) throws {
        let cap = SiftRuleSum.cap
        for sum in sums where sum.isValid {
            try execute(
                sql: """
                    INSERT INTO sift_sums (runId, rule, calls, bytesIn, bytesOut, linesLeftOut)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                    ON CONFLICT (runId, rule) DO UPDATE SET
                        calls = CASE WHEN calls > ?7 - excluded.calls THEN ?7
                            ELSE calls + excluded.calls END,
                        bytesIn = CASE WHEN bytesIn > ?7 - excluded.bytesIn THEN ?7
                            ELSE bytesIn + excluded.bytesIn END,
                        bytesOut = MIN(
                            CASE WHEN bytesOut > ?7 - excluded.bytesOut THEN ?7
                                ELSE bytesOut + excluded.bytesOut END,
                            CASE WHEN bytesIn > ?7 - excluded.bytesIn THEN ?7
                                ELSE bytesIn + excluded.bytesIn END),
                        linesLeftOut = CASE WHEN linesLeftOut > ?7 - excluded.linesLeftOut THEN ?7
                            ELSE linesLeftOut + excluded.linesLeftOut END
                    """,
                arguments: [
                    id.rawValue, sum.rule, sum.calls, sum.bytesIn, sum.bytesOut,
                    sum.linesLeftOut, cap,
                ])
        }
    }

    /// The stored sums of run `id`, the rule that left out most bytes first. A row whose rule is
    /// not on the list is left out.
    public func siftSums(runId id: RunID) throws -> [SiftRuleSum] {
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT rule, calls, bytesIn, bytesOut, linesLeftOut FROM sift_sums
                WHERE runId = ? ORDER BY bytesIn - bytesOut DESC, rule
                """, arguments: [id.rawValue])
        return rows.compactMap { row in
            let sum = SiftRuleSum(
                rule: row["rule"], calls: row["calls"], bytesIn: row["bytesIn"],
                bytesOut: row["bytesOut"], linesLeftOut: row["linesLeftOut"])
            return sum.isValid ? sum : nil
        }
    }
}
