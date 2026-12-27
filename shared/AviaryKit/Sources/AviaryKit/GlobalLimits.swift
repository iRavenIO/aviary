import Foundation

/// The eight number and choice keys, read from the effective
/// Global configuration. Each default equals the value the code had before the key existed, and
/// each value is held to the schema's range again here, so a document that skipped the schema
/// cannot lower a safety limit.
public struct GlobalLimits: Sendable, Equatable {
    /// `log.sealPolicy`: `hybrid` or `pq`.
    public var sealPolicy: SealPolicy
    /// `log.heartbeatSeconds`, 15 to 600.
    public var heartbeatSeconds: Int
    /// `vm.standbyIdleSeconds`, 30 to 3600.
    public var standbyIdleSeconds: Int
    /// `vm.freeSpacePauseGB`, 2 to 200. Never below 2 GB.
    public var freeSpacePauseGB: Int
    /// `vm.freeSpaceStartGB`, 5 to 500, and never below the pause mark.
    public var freeSpaceStartGB: Int
    /// `access.answerTimeoutSeconds`, 30 to 120: the guest waits 125 s.
    public var answerTimeoutSeconds: Int
    /// `desktop.idleMinutes`, 5 to 480.
    public var desktopIdleMinutes: Int
    /// `images.sessionIdleMinutes`, 15 to 480.
    public var imageSessionIdleMinutes: Int

    /// Today's values.
    public static let standard = GlobalLimits()

    public init(
        sealPolicy: SealPolicy = .hybrid, heartbeatSeconds: Int = 60,
        standbyIdleSeconds: Int = 60, freeSpacePauseGB: Int = 2, freeSpaceStartGB: Int = 5,
        answerTimeoutSeconds: Int = 120, desktopIdleMinutes: Int = 30,
        imageSessionIdleMinutes: Int = 120
    ) {
        self.sealPolicy = sealPolicy
        self.heartbeatSeconds = Self.clamp(heartbeatSeconds, 15, 600)
        self.standbyIdleSeconds = Self.clamp(standbyIdleSeconds, 30, 3600)
        let pause = Self.clamp(freeSpacePauseGB, 2, 200)
        self.freeSpacePauseGB = pause
        self.freeSpaceStartGB = Self.clamp(max(freeSpaceStartGB, pause), 5, 500)
        self.answerTimeoutSeconds = Self.clamp(answerTimeoutSeconds, 30, 120)
        self.desktopIdleMinutes = Self.clamp(desktopIdleMinutes, 5, 480)
        self.imageSessionIdleMinutes = Self.clamp(imageSessionIdleMinutes, 15, 480)
    }

    /// The limits of `settings`; a key it leaves out keeps today's value.
    public init(_ settings: ConfigGlobal) {
        let d = GlobalLimits()
        self.init(
            sealPolicy: settings.log?.sealPolicy.flatMap { SealPolicy(rawValue: $0.rawValue) }
                ?? d.sealPolicy,
            heartbeatSeconds: settings.log?.heartbeatSeconds ?? d.heartbeatSeconds,
            standbyIdleSeconds: settings.vm?.standbyIdleSeconds ?? d.standbyIdleSeconds,
            freeSpacePauseGB: settings.vm?.freeSpacePauseGB ?? d.freeSpacePauseGB,
            freeSpaceStartGB: settings.vm?.freeSpaceStartGB ?? d.freeSpaceStartGB,
            answerTimeoutSeconds: settings.access?.answerTimeoutSeconds ?? d.answerTimeoutSeconds,
            desktopIdleMinutes: settings.desktop?.idleMinutes ?? d.desktopIdleMinutes,
            imageSessionIdleMinutes: settings.images?.sessionIdleMinutes
                ?? d.imageSessionIdleMinutes)
    }

    private static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), high)
    }
}
