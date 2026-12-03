//
//  PhoenixSocketTests.swift
//  QiscusRealtimeTests
//
//  Connection lifecycle: join, heartbeat, reconnect, fallback. Fake transport and clock, no network.
//

import XCTest
@testable import QiscusRealtime

class PhoenixSocketTests: XCTestCase {
    private var harness: PhoenixHarness!
    private var recorder: PhoenixRecorder { return harness.recorder }

    override func setUp() {
        super.setUp()
        harness = PhoenixHarness()
    }

    override func tearDown() {
        harness = nil
        super.tearDown()
    }

    private func queryValue(_ url: URL, _ name: String) -> String? {
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    // MARK: Connect

    func testConnectOpensSocketWithTokenAndVsn() {
        harness.connect()
        XCTAssertEqual(harness.socketTokenCalls, 1)
        XCTAssertEqual(harness.transports.count, 1)
        let url = harness.transport.url
        XCTAssertEqual(url.host, "rt.example.com")
        XCTAssertEqual(url.path, "/socket/websocket")
        XCTAssertEqual(queryValue(url, "token"), "socket-token-1")
        XCTAssertEqual(queryValue(url, "vsn"), "2.0.0")
        XCTAssertTrue(harness.transport.openCalled)
        XCTAssertEqual(recorder.states, [.connecting])
        XCTAssertFalse(harness.socket.isConnected)
    }

    func testConnectIsIdempotent() {
        harness.connect()
        harness.connect()
        harness.socket.connect()
        harness.flush()
        XCTAssertEqual(harness.socketTokenCalls, 1)
        XCTAssertEqual(harness.transports.count, 1)
    }

    func testOpenSendsUserJoinWithMatchingRefs() throws {
        let t = harness.connectAndOpen()
        let join = try XCTUnwrap(harness.userJoinFrame(t))
        XCTAssertNotNil(join.joinRef)
        XCTAssertEqual(join.joinRef, join.ref)
        XCTAssertTrue(join.payloadObject.isEmpty)
        XCTAssertFalse(harness.socket.isConnected, "not connected before the join reply")
    }

    func testJoinReplyOkConnectsAndRequestsSync() {
        harness.connectAndJoin()
        XCTAssertTrue(harness.socket.isConnected)
        XCTAssertEqual(recorder.joinedCount, 1)
        XCTAssertEqual(recorder.states, [.connecting, .connected])
    }

    func testRejoinAfterReconnectRequestsSyncAgain() {
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        harness.advance(2)
        harness.openAndJoinLatest()
        XCTAssertEqual(recorder.joinedCount, 2)
        XCTAssertEqual(recorder.states, [.connecting, .connected, .disconnected, .connecting, .connected])
    }

    // MARK: Heartbeat

    func testHeartbeatEvery30SecondsOnPhoenixTopicWithNullJoinRef() throws {
        let t = harness.connectAndJoin()
        harness.advance(29)
        XCTAssertTrue(t.frames(event: "heartbeat").isEmpty)
        harness.advance(1)
        let beats = t.frames(event: "heartbeat")
        XCTAssertEqual(beats.count, 1)
        XCTAssertEqual(beats[0].topic, "phoenix")
        XCTAssertNil(beats[0].joinRef)
        XCTAssertNotNil(beats[0].ref)
        XCTAssertTrue(beats[0].payloadObject.isEmpty)
    }

    func testHeartbeatReplyKeepsConnectionAlive() throws {
        let t = harness.connectAndJoin()
        for expected in 1...3 {
            harness.advance(30)
            let beats = t.frames(event: "heartbeat")
            XCTAssertEqual(beats.count, expected)
            harness.push(t, joinRef: nil, ref: beats.last?.ref, topic: "phoenix", event: "phx_reply",
                         payload: ["status": "ok", "response": [String: Any]()])
        }
        XCTAssertTrue(harness.socket.isConnected)
        XCTAssertEqual(t.closeCount, 0)
        XCTAssertEqual(harness.socketTokenCalls, 1)
    }

    func testMissedHeartbeatReplyClosesAndReconnectsWithFreshToken() {
        let t = harness.connectAndJoin()
        harness.advance(30)                       // heartbeat 1 sent, never answered
        XCTAssertEqual(t.frames(event: "heartbeat").count, 1)
        XCTAssertTrue(harness.socket.isConnected)
        harness.advance(30)                       // next tick: previous heartbeat unanswered
        XCTAssertGreaterThanOrEqual(t.closeCount, 1)
        XCTAssertFalse(harness.socket.isConnected)
        XCTAssertEqual(recorder.states.last, .disconnected)
        harness.advance(2)
        XCTAssertEqual(harness.socketTokenCalls, 2)
        XCTAssertEqual(harness.transports.count, 2)
    }

    func testSendFailureTriggersReconnect() {
        let t = harness.connectAndJoin()
        t.sendError = PhoenixTestError()
        harness.advance(30)                       // heartbeat send fails
        XCTAssertFalse(harness.socket.isConnected)
        harness.advance(2)
        XCTAssertEqual(harness.transports.count, 2)
    }

    // MARK: Reconnect

    func testReconnectFetchesFreshTokenEachAttempt() {
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        XCTAssertEqual(harness.socketTokenCalls, 1)
        harness.advance(2)
        XCTAssertEqual(harness.socketTokenCalls, 2)
        let second = harness.openAndJoinLatest()
        second.simulateClose()
        harness.flush()
        harness.advance(2)
        XCTAssertEqual(harness.socketTokenCalls, 3)
        let tokens = harness.transports.map { queryValue($0.url, "token") ?? "" }
        XCTAssertEqual(tokens, ["socket-token-1", "socket-token-2", "socket-token-3"])
        XCTAssertEqual(Set(tokens).count, 3, "tokens are one-time: never reused")
    }

    func testReconnectBackoffGrowsWhenAttemptsFailAfterFirstJoin() {
        let first = harness.connectAndJoin()
        harness.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError())]
        first.simulateClose()
        harness.flush()
        // attempt 0: delay 1 s (test random picks the upper bound)
        harness.advance(0.9)
        XCTAssertEqual(harness.socketTokenCalls, 1)
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 2)   // fails, next delay 2 s
        harness.advance(1.9)
        XCTAssertEqual(harness.socketTokenCalls, 2)
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 3)   // fails again, next delay 4 s
        harness.advance(3.9)
        XCTAssertEqual(harness.socketTokenCalls, 3)
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 4)   // provider succeeds
        XCTAssertEqual(harness.transports.count, 2)
    }

    func testJoinThenImmediateCloseKeepsGrowingTheBackoff() {
        // risk: resetting on every join ok lets "join ok, close" loop reconnect (token + /sync) every ~1 s
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        harness.advance(1.1)                          // attempt 0: 1 s
        XCTAssertEqual(harness.socketTokenCalls, 2)
        harness.openAndJoinLatest().simulateClose()   // joined, closed right away
        harness.flush()
        harness.advance(1.9)
        XCTAssertEqual(harness.socketTokenCalls, 2, "attempt 1 waits 2 s, not 1 s")
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 3)
        harness.openAndJoinLatest().simulateClose()
        harness.flush()
        harness.advance(3.9)
        XCTAssertEqual(harness.socketTokenCalls, 3, "attempt 2 waits 4 s")
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 4)
        XCTAssertEqual(recorder.joinedCount, 3, "one sync per join, at the backoff pace")
    }

    func testBackoffResetsOnlyAfterTheConnectionStayedUpThirtySeconds() {
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        harness.advance(1.1)
        harness.openAndJoinLatest().simulateClose()   // quick close: next delay 2 s
        harness.flush()
        harness.advance(2.1)
        XCTAssertEqual(harness.socketTokenCalls, 3)
        let stable = harness.openAndJoinLatest()
        harness.advance(29.5)
        XCTAssertTrue(harness.socket.isConnected)
        harness.advance(1)                            // 30 s joined: backoff starts over; heartbeat 1 sent
        XCTAssertEqual(stable.frames(event: "heartbeat").count, 1)
        harness.push(stable, joinRef: nil, ref: stable.frames(event: "heartbeat").last?.ref, topic: "phoenix", event: "phx_reply",
                     payload: ["status": "ok", "response": [String: Any]()])
        stable.simulateClose()
        harness.flush()
        harness.advance(0.9)
        XCTAssertEqual(harness.socketTokenCalls, 3)
        harness.advance(0.2)
        XCTAssertEqual(harness.socketTokenCalls, 4, "first-step delay (1 s) again")
    }

    func testCloseBeforeThirtySecondsDoesNotResetTheBackoff() {
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        harness.advance(1.1)
        let second = harness.openAndJoinLatest()
        harness.advance(29)                           // not yet stable
        second.simulateClose()
        harness.flush()
        harness.advance(1.1)
        XCTAssertEqual(harness.socketTokenCalls, 2, "still attempt 1 (2 s)")
        harness.advance(1)
        XCTAssertEqual(harness.socketTokenCalls, 3)
    }

    // MARK: Connect watchdog

    func testSocketThatNeverOpensIsAbandonedAfterTwentySeconds() {
        let t = harness.connectAndJoin()
        t.simulateClose()
        harness.flush()
        harness.advance(1.1)
        let stuck = harness.transport                 // open() called, never reports open nor failure
        XCTAssertTrue(stuck.openCalled)
        harness.advance(19.9)                         // created at 1.1 s (after the token answer): watchdog at 21.1 s
        XCTAssertEqual(stuck.closeCount, 0)
        harness.advance(0.2)
        XCTAssertEqual(stuck.closeCount, 1, "connect watchdog closes it")
        harness.advance(2.1)
        XCTAssertEqual(harness.transports.count, 3, "and reconnects with a fresh token")
        XCTAssertEqual(harness.socketTokenCalls, 3)
        harness.socket.transportDidOpen(stuck)        // late open of the abandoned socket is ignored
        harness.flush()
        XCTAssertTrue(stuck.frames(event: "phx_join").isEmpty)
        harness.transport.simulateOpen()              // the new one works normally
        harness.flush()
        XCTAssertEqual(harness.transport.frames(event: "phx_join", topic: "user:me").count, 1)
    }

    func testOpenCancelsTheConnectWatchdog() {
        let t = harness.connectAndJoin()
        harness.advance(25)
        XCTAssertEqual(t.closeCount, 0)
        XCTAssertTrue(harness.socket.isConnected)
    }

    func testSocketsThatNeverOpenFallBackAfterThreeAttempts() {
        harness.connect()
        harness.advance(20)                           // attempt 1 watchdog
        harness.advance(1)                            // backoff 1 s
        harness.advance(20)                           // attempt 2 watchdog
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        harness.advance(2)
        harness.advance(20)                           // attempt 3 watchdog
        XCTAssertEqual(recorder.fallbackReasons, ["connect timeout"])
        XCTAssertEqual(harness.transports.count, 3)
        XCTAssertTrue(harness.transports.allSatisfy { $0.closeCount == 1 })
    }

    func testTransportFactoryErrorCountsAsAFailedAttempt() {
        harness.transportFactoryError = PhoenixTestError()
        harness.connect()
        XCTAssertTrue(harness.transports.isEmpty)
        XCTAssertEqual(recorder.disconnectCount, 1)
        harness.transportFactoryError = nil
        harness.advance(1.1)
        XCTAssertEqual(harness.socketTokenCalls, 2)
        harness.openAndJoinLatest()
        XCTAssertTrue(harness.socket.isConnected)
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
    }

    func testUserChannelErrorReconnects() {
        let t = harness.connectAndJoin()
        harness.pushUser(t, event: "phx_error", payload: [String: Any]())
        XCTAssertFalse(harness.socket.isConnected)
        XCTAssertGreaterThanOrEqual(t.closeCount, 1)
        harness.advance(2)
        XCTAssertEqual(harness.transports.count, 2)
    }

    func testUserJoinTimeoutCountsAsFailureAndReconnects() {
        let t = harness.connectAndOpen()
        harness.advance(10)
        XCTAssertGreaterThanOrEqual(t.closeCount, 1)
        harness.advance(2)
        XCTAssertEqual(harness.transports.count, 2)
    }

    func testStaleTransportCallbacksAreIgnored() {
        let first = harness.connectAndJoin()
        first.simulateClose()
        harness.flush()
        harness.advance(2)
        let second = harness.openAndJoinLatest()
        // late callbacks from the dead socket that read their delegate before teardown cleared it
        // (called on the socket directly: the fake's delegate is already nil)
        let inner = "{\"id\":1}"
        // null join_ref, so only the transport identity check can drop it
        let late = try! PhoenixFrame(joinRef: nil, ref: nil, topic: "user:me",
                                     event: "message", payload: ["payload": inner, "ts": 1_733_000_000_000]).encode()
        harness.socket.transport(first, didReceiveText: late)
        harness.socket.transportDidOpen(first)
        harness.socket.transport(first, didCloseWithError: PhoenixTestError())
        harness.flush()
        XCTAssertTrue(harness.socket.isConnected)
        XCTAssertEqual(second.closeCount, 0)
        XCTAssertFalse(recorder.events.contains("message|\(inner)"), "text of the old socket is dropped")
        XCTAssertEqual(second.frames(event: "phx_join", topic: "user:me").count, 1, "no second user:me join")
        XCTAssertEqual(harness.socketTokenCalls, 2, "no reconnect")
        // the same text on the live socket is delivered (control)
        harness.socket.transport(second, didReceiveText: try! PhoenixFrame(joinRef: nil, ref: nil, topic: "user:me", event: "message",
                                                                            payload: ["payload": inner, "ts": 1_733_000_000_000]).encode())
        harness.flush()
        XCTAssertEqual(recorder.events, ["message|\(inner)"])
    }

    func testDisconnectErrorHandedToTheDelegateCarriesNoURL() throws {
        let t = harness.connectAndJoin()
        let failing = "wss://rt.example.com/socket/websocket?token=secret-token&vsn=2.0.0"
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                            userInfo: [NSURLErrorFailingURLStringErrorKey: failing,
                                       NSURLErrorFailingURLErrorKey: URL(string: failing)!,
                                       NSLocalizedDescriptionKey: "The network connection was lost."])
        t.simulateClose(error: error)
        harness.flush()
        let delivered = try XCTUnwrap(recorder.disconnectErrors.last.flatMap { $0 }) as NSError
        XCTAssertEqual(delivered.domain, NSURLErrorDomain)
        XCTAssertEqual(delivered.code, NSURLErrorNetworkConnectionLost)
        XCTAssertEqual(delivered.localizedDescription, "The network connection was lost.")
        XCTAssertFalse("\(delivered)".contains("secret-token"))
        XCTAssertNil(delivered.userInfo[NSURLErrorFailingURLErrorKey])
        XCTAssertNil(delivered.userInfo[NSURLErrorFailingURLStringErrorKey])
    }

    // MARK: Fallback

    func testFallbackAfterThreeTokenFailuresCalledOnce() {
        harness.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        harness.connect()
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        harness.advance(2)                            // second attempt
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        harness.advance(3)                            // third attempt fails -> fallback
        XCTAssertEqual(harness.socketTokenCalls, 3)
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
        harness.advance(600)
        XCTAssertEqual(harness.socketTokenCalls, 3, "client stops after fallback")
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
        XCTAssertTrue(harness.transports.isEmpty)
        XCTAssertEqual(recorder.states.last, .disconnected)
    }

    func testFallbackAfterThreeSocketClosesBeforeJoin() {
        harness.connectAndOpen().simulateClose()
        harness.flush()
        harness.advance(2)
        harness.transport.simulateOpen()
        harness.flush()
        harness.transport.simulateClose()
        harness.flush()
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        harness.advance(3)
        harness.transport.simulateClose(error: PhoenixTestError())
        harness.flush()
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
        XCTAssertEqual(harness.transports.count, 3)
        harness.advance(600)
        XCTAssertEqual(harness.transports.count, 3)
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
    }

    func testFallbackAfterThreeJoinErrors() throws {
        for round in 0..<3 {
            if round == 0 {
                harness.connect()
            } else {
                harness.advance(round == 1 ? 2 : 3)
            }
            let t = harness.transport
            t.simulateOpen()
            harness.flush()
            harness.replyError(t, to: try XCTUnwrap(harness.userJoinFrame(t)))
        }
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
        XCTAssertEqual(harness.transports.count, 3)
        harness.advance(600)
        XCTAssertEqual(harness.transports.count, 3)
    }

    func testTwoFailuresThenSuccessDoesNotFallBack() {
        harness.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError())]
        harness.connect()
        harness.advance(2)
        harness.advance(3)
        XCTAssertEqual(harness.transports.count, 1)
        harness.openAndJoinLatest()
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        XCTAssertTrue(harness.socket.isConnected)
    }

    func testNeverFallsBackAfterFirstSuccessfulJoin() {
        let first = harness.connectAndJoin()
        harness.socketTokenResults = Array(repeating: Result<String, Error>.failure(PhoenixTestError()), count: 6)
        first.simulateClose()
        harness.flush()
        for _ in 0..<6 { harness.advance(61) }
        XCTAssertGreaterThanOrEqual(harness.socketTokenCalls, 7)
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        harness.advance(61)                           // provider succeeds again
        XCTAssertEqual(harness.transports.count, 2)
    }

    func testTokenProviderThatNeverRepliesCountsAsFailure() {
        var captured: [(Result<String, Error>) -> Void] = []
        let socket = PhoenixSocket(
            socketURL: URL(string: "wss://rt.example.com")!,
            userEmail: "me@example.com",
            socketTokenProvider: { completion in captured.append(completion) },
            roomTokenProvider: { _, completion in completion(.failure(PhoenixTestError())) },
            realtimeDelegate: { nil },
            phoenixDelegate: { nil },
            queue: DispatchQueue(label: "com.qiscus.realtime.phoenix.test.silent"),
            scheduler: harness.scheduler,
            transportFactory: { FakePhoenixTransport(url: $0) },
            random: { $0.upperBound },
            deliver: { $0() })
        socket.connect()
        socket.queue.sync {}
        XCTAssertEqual(captured.count, 1)
        socket.queue.sync { harness.scheduler.advance(by: 15) }      // token timeout
        socket.queue.sync { harness.scheduler.advance(by: 1) }       // backoff
        socket.queue.sync {}
        XCTAssertEqual(captured.count, 2)
        // a late answer for the first attempt is ignored
        captured[0](.success("late"))
        socket.queue.sync {}
        socket.queue.sync {}
        XCTAssertFalse(socket.isConnected)
    }

    func testAllowsFallbackFalseNeverFallsBackAndKeepsReconnectingCappedAtSixtySeconds() {
        harness.socket.allowsFallback = false
        XCTAssertFalse(harness.socket.allowsFallback)
        harness.socketTokenResults = Array(repeating: Result<String, Error>.failure(PhoenixTestError()), count: 9)
        harness.connect()                             // failure 1 at t = 0
        // delays 1, 2, 4, 8, 16, 32, 60, 60 (random = upper bound). A failure is handled when the token
        // answer is processed, i.e. at the end of each advance, so every step is measured from there.
        for (index, delay) in [1.0, 2, 4, 8, 16, 32, 60, 60].enumerated() {
            harness.advance(delay - 0.1)
            XCTAssertEqual(harness.socketTokenCalls, index + 1, "waits \(delay) s before attempt \(index + 2)")
            harness.advance(0.2)
            XCTAssertEqual(harness.socketTokenCalls, index + 2)
        }
        XCTAssertTrue(recorder.fallbackReasons.isEmpty, "never falls back")
        harness.advance(60.1)                         // provider succeeds now
        XCTAssertEqual(harness.transports.count, 1)
        harness.openAndJoinLatest()
        XCTAssertTrue(harness.socket.isConnected)
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
    }

    func testAllowsFallbackFalseAlsoCoversJoinRefusals() throws {
        harness.socket.allowsFallback = false
        harness.connect()
        for delay in [1.0, 2, 4, 8, 16] {
            let t = harness.transport
            t.simulateOpen()
            harness.flush()
            harness.replyError(t, to: try XCTUnwrap(harness.userJoinFrame(t)))
            harness.advance(delay + 0.1)
        }
        XCTAssertTrue(recorder.fallbackReasons.isEmpty)
        XCTAssertEqual(harness.transports.count, 6)
    }

    func testStaleFallbackIsDroppedWhenTheOwnerAlreadyReconnected() {
        let h = PhoenixHarness(deferDelivery: true)
        h.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        h.connect()
        h.advance(1)
        h.advance(2)                                  // third failure: fallback queued for delivery
        XCTAssertEqual(h.socketTokenCalls, 3)
        h.connect()                                   // owner starts a new session before the main queue ran
        h.runDeliveries()
        XCTAssertTrue(h.recorder.fallbackReasons.isEmpty, "fallback of the old session is not delivered")
        XCTAssertEqual(h.transports.count, 1, "new session is connecting")
    }

    func testQueuedFallbackLosesTheRaceAgainstTheOwnersConnect() {
        // the owner's connect() runs on main BEFORE the queued fallback block and before the socket queue
        // has started the new session: the fallback must already be stale
        let h = PhoenixHarness(deferDelivery: true)
        h.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        h.connect()
        h.advance(1)
        h.advance(2)                                  // fallback queued for delivery
        let release = h.blockSocketQueue()
        h.socket.connect()                            // socket queue blocked: startSession has not run
        h.runDeliveries(flushFirst: false)
        XCTAssertTrue(h.recorder.fallbackReasons.isEmpty)
        release()
        h.flush()
        XCTAssertEqual(h.transports.count, 1, "the new session connects")
    }

    func testQueuedFallbackLosesTheRaceAgainstTheOwnersDisconnect() {
        let h = PhoenixHarness(deferDelivery: true)
        h.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        h.connect()
        h.advance(1)
        h.advance(2)
        let release = h.blockSocketQueue()
        h.socket.disconnect()
        h.runDeliveries(flushFirst: false)
        XCTAssertTrue(h.recorder.fallbackReasons.isEmpty)
        release()
        h.flush()
    }

    func testRepeatedConnectDoesNotDropTheRunningSessionsCallbacks() {
        let h = PhoenixHarness(deferDelivery: true)
        h.connectAndJoin()                            // joined notification queued
        h.socket.connect()                            // idempotent connect while active
        h.runDeliveries()
        XCTAssertEqual(h.recorder.joinedCount, 1, "the owner still runs its sync")
    }

    func testFallbackIsDeliveredWhenStillCurrent() {
        let h = PhoenixHarness(deferDelivery: true)
        h.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        h.connect()
        h.advance(1)
        h.advance(2)
        h.runDeliveries()
        XCTAssertEqual(h.recorder.fallbackReasons.count, 1)
    }

    func testStaleFallbackIsDroppedAfterDisconnect() {
        let h = PhoenixHarness(deferDelivery: true)
        h.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        h.connect()
        h.advance(1)
        h.advance(2)
        h.socket.disconnect()
        h.runDeliveries()
        XCTAssertTrue(h.recorder.fallbackReasons.isEmpty)
    }

    func testLateSocketTokenOfAnEarlierSessionIsIgnored() {
        harness.captureSocketTokens = true
        harness.connect()                             // session 1 waits for token #0
        harness.socket.disconnect()
        harness.connect()                             // session 2 waits for token #1
        XCTAssertEqual(harness.capturedSocketTokens.count, 2)
        harness.answerSocketToken(0, .success("old-token"))
        XCTAssertTrue(harness.transports.isEmpty, "late token of session 1 opens nothing")
        harness.answerSocketToken(1, .success("new-token"))
        XCTAssertEqual(harness.transports.count, 1)
        XCTAssertEqual(queryValue(harness.transport.url, "token"), "new-token")
        harness.answerSocketToken(1, .success("again"))   // a second completion is ignored too
        XCTAssertEqual(harness.transports.count, 1)
    }

    func testLateSocketTokenAfterTimeoutDoesNotOpenASecondSocket() {
        harness.captureSocketTokens = true
        harness.connect()
        harness.advance(15)                           // token timeout
        harness.advance(1)                            // backoff, attempt 2 asks token #1
        XCTAssertEqual(harness.capturedSocketTokens.count, 2)
        harness.answerSocketToken(0, .success("late"))
        XCTAssertTrue(harness.transports.isEmpty)
        harness.answerSocketToken(1, .success("fresh"))
        XCTAssertEqual(harness.transports.count, 1)
        XCTAssertEqual(queryValue(harness.transport.url, "token"), "fresh")
    }

    func testANewSessionAfterAnEarlierJoinCanStillFallBack() {
        // session 1 joined once; session 2 starts while the gateway is down: "both" must still
        // fall back after 3 failures (the earlier join does not count for this session)
        _ = harness.connectAndJoin()
        harness.socket.disconnect()
        harness.flush()
        let callsBefore = harness.socketTokenCalls
        harness.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]

        harness.connect()
        harness.advance(2)
        harness.advance(3)

        XCTAssertEqual(harness.socketTokenCalls, callsBefore + 3)
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
    }

    func testConnectAfterFallbackStartsANewSession() {
        harness.socketTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        harness.connect()
        harness.advance(2)
        harness.advance(3)
        XCTAssertEqual(recorder.fallbackReasons.count, 1)
        harness.connect()
        XCTAssertEqual(harness.socketTokenCalls, 4)
        XCTAssertEqual(harness.transports.count, 1)
    }

    // MARK: Disconnect

    func testDisconnectClosesSocketAndStopsReconnect() {
        let t = harness.connectAndJoin()
        harness.socket.disconnect()
        harness.flush()
        XCTAssertGreaterThanOrEqual(t.closeCount, 1)
        XCTAssertFalse(harness.socket.isConnected)
        XCTAssertEqual(recorder.states.last, .disconnected)
        XCTAssertEqual(recorder.disconnectCount, 1)
        harness.advance(600)
        XCTAssertEqual(harness.socketTokenCalls, 1)
        XCTAssertEqual(harness.transports.count, 1)
    }

    func testDisconnectCancelsPendingReconnect() {
        let t = harness.connectAndJoin()
        t.simulateClose()
        harness.flush()
        harness.socket.disconnect()
        harness.flush()
        harness.advance(600)
        XCTAssertEqual(harness.socketTokenCalls, 1)
    }

    func testDisconnectWhileFetchingTokenIgnoresLateToken() {
        var captured: [(Result<String, Error>) -> Void] = []
        let socket = PhoenixSocket(
            socketURL: URL(string: "wss://rt.example.com")!,
            userEmail: "me@example.com",
            socketTokenProvider: { completion in captured.append(completion) },
            roomTokenProvider: { _, completion in completion(.failure(PhoenixTestError())) },
            realtimeDelegate: { nil },
            phoenixDelegate: { nil },
            queue: DispatchQueue(label: "com.qiscus.realtime.phoenix.test.late"),
            scheduler: FakePhoenixScheduler(),
            transportFactory: { url in
                XCTFail("no transport expected after disconnect: \(url)")
                return FakePhoenixTransport(url: url)
            },
            random: { $0.upperBound },
            deliver: { $0() })
        socket.connect()
        socket.queue.sync {}
        socket.disconnect()
        socket.queue.sync {}
        captured[0](.success("late"))
        socket.queue.sync {}
        socket.queue.sync {}
        XCTAssertFalse(socket.isConnected)
    }

    func testRoomsAreKeptAcrossDisconnectAndRejoinedOnConnect() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        harness.socket.disconnect()
        harness.flush()
        harness.connect()
        let second = harness.openAndJoinLatest()
        XCTAssertNotNil(harness.roomJoinFrame(second, roomId: "9"))
    }
}
