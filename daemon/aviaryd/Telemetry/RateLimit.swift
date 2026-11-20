import AviaryKit

/// The per-VM rate limits of the vsock handler (spec 7.7: "per-run rate limits").
///
/// A VM in M1 belongs to one run or one build, so the limit is kept per VM. It covers every
/// frame the guest sends on every channel of that VM, counted once as a message and once by its
/// payload bytes.
///
/// Spec is silent: every number here, and what happens to a guest above the limit. Aviary
/// applies back pressure: the host stops reading that VM's channels until the guest is within
/// the limit again. Nothing is dropped and no channel is closed for it, so a burst of build
/// output is slowed down, not lost, and a flood costs the host no memory.
public struct RateLimit: Sendable, Equatable, Hashable {
    /// Frames per second, on average.
    public var messagesPerSecond: Double
    /// Frames that may arrive at once before the limit applies.
    public var messageBurst: Double
    /// Payload bytes per second, on average.
    public var bytesPerSecond: Double
    /// Payload bytes that may arrive at once before the limit applies. Never below one full
    /// frame, so every frame fits.
    public var byteBurst: Double

    public init(
        messagesPerSecond: Double, messageBurst: Double, bytesPerSecond: Double,
        byteBurst: Double
    ) {
        self.messagesPerSecond = max(messagesPerSecond, 1)
        self.messageBurst = max(messageBurst, 1)
        self.bytesPerSecond = max(bytesPerSecond, 1)
        self.byteBurst = max(byteBurst, Double(Frame.maxPayloadLength))
    }

    /// The limit of every VM. Spec is silent: 1,000 frames and 8 MiB per second, with bursts of
    /// 2,000 frames and 16 MiB. A build that prints a lot stays well below it, since the guest
    /// sends up to 64 KiB of output per event.
    public static let perVM = RateLimit(
        messagesPerSecond: 1_000, messageBurst: 2_000,
        bytesPerSecond: 8 * 1_048_576, byteBurst: 16 * 1_048_576)
}

/// Two token buckets, one for frames and one for bytes, as a pure value.
///
/// `reserve` takes the cost of one frame at once and returns how long the caller must wait
/// before it handles the frame. The cost is taken even when the caller must wait, so frames that
/// arrive while the bucket is empty queue up behind each other and each waits longer.
public struct RateLimiter: Sendable {
    public let limit: RateLimit
    private var messageTokens: Double
    private var byteTokens: Double
    private var updatedAt: Duration?

    public init(limit: RateLimit) {
        self.limit = limit
        messageTokens = limit.messageBurst
        byteTokens = limit.byteBurst
    }

    /// Takes the cost of one frame with `bytes` of payload at time `now` and returns the wait.
    /// The wait is zero while the VM is within its limit.
    public mutating func reserve(bytes: Int, now: Duration) -> Duration {
        refill(now: now)
        messageTokens -= 1
        byteTokens -= Double(max(bytes, 0))
        let messageWait = messageTokens < 0 ? -messageTokens / limit.messagesPerSecond : 0
        let byteWait = byteTokens < 0 ? -byteTokens / limit.bytesPerSecond : 0
        return .seconds(max(messageWait, byteWait))
    }

    /// True when both buckets are at least half full. A VM that was slowed down counts as back
    /// within its limit only then, so one flood is reported once and not once per frame.
    public var hasHeadroom: Bool {
        messageTokens >= limit.messageBurst / 2 && byteTokens >= limit.byteBurst / 2
    }

    private mutating func refill(now: Duration) {
        defer { updatedAt = now }
        guard let updatedAt, now > updatedAt else { return }
        let elapsed = (now - updatedAt).seconds
        messageTokens = min(
            limit.messageBurst, messageTokens + elapsed * limit.messagesPerSecond)
        byteTokens = min(limit.byteBurst, byteTokens + elapsed * limit.bytesPerSecond)
    }
}

extension Duration {
    /// The duration in seconds, as a floating-point number.
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
