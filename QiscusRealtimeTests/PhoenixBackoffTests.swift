//
//  PhoenixBackoffTests.swift
//  QiscusRealtimeTests
//

import XCTest
@testable import QiscusRealtime

class PhoenixBackoffTests: XCTestCase {

    func testCeilingDoublesFromOneSecondAndCapsAtSixty() {
        let backoff = PhoenixBackoff()
        XCTAssertEqual(backoff.ceiling(attempt: 0), 1)
        XCTAssertEqual(backoff.ceiling(attempt: 1), 2)
        XCTAssertEqual(backoff.ceiling(attempt: 2), 4)
        XCTAssertEqual(backoff.ceiling(attempt: 5), 32)
        XCTAssertEqual(backoff.ceiling(attempt: 6), 60)
        XCTAssertEqual(backoff.ceiling(attempt: 100), 60)
        XCTAssertEqual(backoff.ceiling(attempt: Int.max), 60)
    }

    func testNegativeAttemptIsTreatedAsFirst() {
        XCTAssertEqual(PhoenixBackoff().ceiling(attempt: -3), 1)
    }

    func testDelayStaysBetweenHalfAndFullCeiling() {
        let backoff = PhoenixBackoff()
        for attempt in 0..<20 {
            let d = backoff.ceiling(attempt: attempt)
            let low = backoff.delay(attempt: attempt, random: { $0.lowerBound })
            let high = backoff.delay(attempt: attempt, random: { $0.upperBound })
            let mid = backoff.delay(attempt: attempt, random: { ($0.lowerBound + $0.upperBound) / 2 })
            XCTAssertEqual(low, d / 2, accuracy: 1e-9, "attempt \(attempt)")
            XCTAssertEqual(high, d, accuracy: 1e-9, "attempt \(attempt)")
            XCTAssertGreaterThanOrEqual(mid, d / 2)
            XCTAssertLessThanOrEqual(mid, d)
        }
    }

    func testDelayNeverExceedsCapWithRealRandom() {
        let backoff = PhoenixBackoff()
        for attempt in 0..<200 {
            let value = backoff.delay(attempt: attempt, random: { Double.random(in: $0) })
            XCTAssertLessThanOrEqual(value, 60)
            XCTAssertGreaterThanOrEqual(value, backoff.ceiling(attempt: attempt) / 2)
        }
    }

    // MARK: Token bucket

    func testBucketAllowsBurstOfThreeThenDenies() {
        var bucket = PhoenixTokenBucket(capacity: 3, refillPerSecond: 1)
        XCTAssertTrue(bucket.tryTake(now: 100))
        XCTAssertTrue(bucket.tryTake(now: 100))
        XCTAssertTrue(bucket.tryTake(now: 100))
        XCTAssertFalse(bucket.tryTake(now: 100))
    }

    func testBucketRefillsOneTokenPerSecond() {
        var bucket = PhoenixTokenBucket(capacity: 3, refillPerSecond: 1)
        for _ in 0..<3 { XCTAssertTrue(bucket.tryTake(now: 0)) }
        XCTAssertFalse(bucket.tryTake(now: 0.5))
        XCTAssertTrue(bucket.tryTake(now: 1.0))
        XCTAssertFalse(bucket.tryTake(now: 1.5))
        XCTAssertTrue(bucket.tryTake(now: 2.0))
    }

    func testBucketNeverExceedsCapacity() {
        var bucket = PhoenixTokenBucket(capacity: 3, refillPerSecond: 1)
        for _ in 0..<3 { XCTAssertTrue(bucket.tryTake(now: 0)) }
        // long idle: only 3 tokens come back
        for _ in 0..<3 { XCTAssertTrue(bucket.tryTake(now: 1000)) }
        XCTAssertFalse(bucket.tryTake(now: 1000))
    }

    func testBucketTimeUntilNextToken() {
        var bucket = PhoenixTokenBucket(capacity: 3, refillPerSecond: 1)
        XCTAssertEqual(bucket.timeUntilNextToken(now: 0), 0)
        for _ in 0..<3 { XCTAssertTrue(bucket.tryTake(now: 0)) }
        XCTAssertEqual(bucket.timeUntilNextToken(now: 0), 1, accuracy: 1e-9)
        XCTAssertEqual(bucket.timeUntilNextToken(now: 0.25), 0.75, accuracy: 1e-9)
        XCTAssertEqual(bucket.timeUntilNextToken(now: 1), 0, accuracy: 1e-9)
    }

    func testBucketIgnoresClockGoingBackwards() {
        var bucket = PhoenixTokenBucket(capacity: 3, refillPerSecond: 1)
        for _ in 0..<3 { XCTAssertTrue(bucket.tryTake(now: 10)) }
        XCTAssertFalse(bucket.tryTake(now: 5))
    }
}
