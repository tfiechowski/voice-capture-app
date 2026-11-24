import Foundation

/// Exponential backoff with jitter. Pure value type; randomness is injectable for tests.
public struct RetryPolicy: Sendable {
    public var baseDelay: TimeInterval
    public var multiplier: Double
    public var maxDelay: TimeInterval
    /// Total attempts (including the first) before an automatically retried delivery becomes `failed`.
    public var maxAttempts: Int
    public var maxRetryAfter: TimeInterval
    /// Returns a value in 0...1.
    public var random: @Sendable () -> Double

    public init(baseDelay: TimeInterval = 30, multiplier: Double = 2, maxDelay: TimeInterval = 3600,
                maxAttempts: Int = 10, maxRetryAfter: TimeInterval = 86_400,
                random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.baseDelay = baseDelay; self.multiplier = multiplier; self.maxDelay = maxDelay
        self.maxAttempts = maxAttempts; self.maxRetryAfter = maxRetryAfter; self.random = random
    }

    /// "Equal jitter": half the exponential delay is fixed, half is random. Never zero, never a tight loop.
    public func backoff(afterAttempt attempt: Int) -> TimeInterval {
        let exponent = Double(max(attempt, 1) - 1)
        let raw = min(maxDelay, baseDelay * pow(multiplier, exponent))
        return raw / 2 + (raw / 2) * min(max(random(), 0), 1)
    }

    /// Backoff, but never earlier than a (clamped) server-provided Retry-After.
    public func delay(afterAttempt attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let server = min(max(retryAfter ?? 0, 0), maxRetryAfter)
        return max(backoff(afterAttempt: attempt), server)
    }

    public func hasAttemptsRemaining(afterAttempt attempt: Int) -> Bool { attempt < maxAttempts }
}
