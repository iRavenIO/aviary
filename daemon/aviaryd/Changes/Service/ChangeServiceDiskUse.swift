import AviaryKit
import AviaryStorage
import Foundation

extension ChangeService {
    /// Measures an ended run's real size, stores it and returns it.
    /// `notFound` for an unknown run; `invalidState` while the run is not over and while a
    /// delete holds or has deleted it. The measure only reads, so it claims no project root.
    public func runDiskUse(_ run: RunID) async throws(AviaryError) -> RunDiskUseReply {
        try refuseStopping()
        try refuseDeleting(run)
        let meter = RunDiskMeter(database: database, data: data)
        let use: RunDiskUse
        let seen: RunDiskStamp
        do {
            (use, seen) = try await meter.measureStamped(run)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The run's size could not be measured: \(error)")
        }
        if let hold = measureHold {
            await Task.detached(executorPreference: DiskWork.executor) { hold() }.value
        }
        // A delete that began during the walk wins: nothing is stored for it.
        try refuseDeleting(run)
        let now = clock()
        // stored only when no clean-up or other measure stored a newer value since
        // the walk began; else the newer stored value is the answer.
        let stored = try await db(write: true) {
            try $0.setRunDiskUse(id: run, use: use, measuredAt: now, ifUnchangedSince: seen)
        }
        if !stored, let row = try await db({ try $0.run(id: run) }),
            let bytes = row.diskBytes, let measuredAt = row.diskMeasuredAt
        {
            return RunDiskUseReply(
                runId: run.rawValue, diskBytes: bytes,
                diskApparentBytes: row.diskApparentBytes ?? bytes, measuredAt: measuredAt)
        }
        return RunDiskUseReply(
            runId: run.rawValue, diskBytes: use.bytes, diskApparentBytes: use.apparentBytes,
            measuredAt: now)
    }
}
