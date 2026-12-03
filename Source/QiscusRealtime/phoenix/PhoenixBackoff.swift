//
//  PhoenixBackoff.swift
//  QiscusRealtime
//
//  Exponential backoff with jitter and the typing token bucket.
//

import Foundation

struct PhoenixBackoff {
    var base: TimeInterval = 1
    var factor: Double = 2
    var cap: TimeInterval = 60

    init(base: TimeInterval = 1, factor: Double = 2, cap: TimeInterval = 60) {
        self.base = base
        self.factor = factor
        self.cap = cap
    }

    /// Upper bound of the delay for the given attempt (0 based): min(cap, base * factor^attempt).
    func ceiling(attempt: Int) -> TimeInterval {
        let exponent = Double(max(0, min(attempt, 60)))
        let value = base * pow(factor, exponent)
        if value.isNaN || value > cap { return cap }
        return value
    }

    /// delay = d/2 + random(0...d/2), d = ceiling(attempt)
    func delay(attempt: Int, random: (ClosedRange<Double>) -> Double) -> TimeInterval {
        let d = ceiling(attempt: attempt)
        return d / 2 + random(0...(d / 2))
    }
}

/// Token bucket driven by an injected clock value.
struct PhoenixTokenBucket {
    let capacity: Double
    let refillPerSecond: Double
    private(set) var tokens: Double
    private var lastRefill: TimeInterval?

    private static let epsilon = 1e-9

    init(capacity: Int = 3, refillPerSecond: Double = 1) {
        self.capacity = Double(capacity)
        self.refillPerSecond = refillPerSecond
        self.tokens = Double(capacity)
    }

    private func projectedTokens(now: TimeInterval) -> Double {
        guard let last = lastRefill else { return tokens }
        let elapsed = max(0, now - last)
        return min(capacity, tokens + elapsed * refillPerSecond)
    }

    mutating func tryTake(now: TimeInterval) -> Bool {
        tokens = projectedTokens(now: now)
        lastRefill = now
        if tokens >= 1 - PhoenixTokenBucket.epsilon {
            tokens = max(0, tokens - 1)
            return true
        }
        return false
    }

    /// Seconds until one token is available (0 when available now).
    func timeUntilNextToken(now: TimeInterval) -> TimeInterval {
        let available = projectedTokens(now: now)
        if available >= 1 - PhoenixTokenBucket.epsilon { return 0 }
        guard refillPerSecond > 0 else { return .infinity }
        return (1 - available) / refillPerSecond
    }
}
