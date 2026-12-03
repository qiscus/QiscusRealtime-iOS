//
//  PhoenixRoomTests.swift
//  QiscusRealtimeTests
//
//  room:<id> channels and typing publish throttle. Fake transport and clock, no network.
//
//  Note: advances stay below 30 s while a socket is open, because the fake server never answers heartbeats.
//

import XCTest
@testable import QiscusRealtime

class PhoenixRoomTests: XCTestCase {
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

    private func typingFrames(_ t: FakePhoenixTransport) -> [PhoenixFrame] {
        return t.frames(event: "typing")
    }

    private func status(_ frame: PhoenixFrame) -> Int? {
        return frame.payloadObject["status"] as? Int
    }

    // MARK: Join / leave

    func testJoinRoomBeforeUserChannelWaitsThenJoinsWithRoomToken() throws {
        XCTAssertTrue(harness.socket.joinRoom(roomId: "77"))
        let t = harness.connectAndOpen()
        XCTAssertTrue(harness.roomTokenCalls.isEmpty, "rooms join only after user:me joined")
        harness.replyOk(t, to: try XCTUnwrap(harness.userJoinFrame(t)))
        XCTAssertEqual(harness.roomTokenCalls, ["77"])
        let join = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "77"))
        XCTAssertEqual(join.payloadObject["token"] as? String, "room-token-1")
        XCTAssertNotNil(join.joinRef)
        XCTAssertEqual(join.joinRef, join.ref)
        XCTAssertEqual(join.topic, "room:77")
    }

    func testJoinRoomWhenAlreadyConnectedJoinsImmediately() throws {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "5"))
        harness.flush()
        XCTAssertNotNil(harness.roomJoinFrame(t, roomId: "5"))
        XCTAssertEqual(harness.roomTokenCalls, ["5"])
    }

    func testJoinSameRoomTwiceJoinsOnce() {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "5"))
        harness.flush()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "5"))
        harness.flush()
        XCTAssertEqual(t.frames(event: "phx_join", topic: "room:5").count, 1)
    }

    func testEmptyRoomIdIsRejected() {
        XCTAssertFalse(harness.socket.joinRoom(roomId: ""))
    }

    func testRoomCapIs200() {
        for i in 0..<200 {
            XCTAssertTrue(harness.socket.joinRoom(roomId: "r\(i)"), "room \(i)")
        }
        XCTAssertFalse(harness.socket.joinRoom(roomId: "r200"))
        XCTAssertFalse(harness.socket.joinRoom(roomId: "r201"))
        // already wanted rooms are still accepted
        XCTAssertTrue(harness.socket.joinRoom(roomId: "r0"))
        // leaving frees a slot
        harness.socket.leaveRoom(roomId: "r0")
        XCTAssertTrue(harness.socket.joinRoom(roomId: "r200"))
    }

    func testRoomCapAlsoAppliesWhileConnected() {
        harness.connectAndJoin()
        for i in 0..<200 {
            XCTAssertTrue(harness.socket.joinRoom(roomId: "r\(i)"))
        }
        harness.flush()
        XCTAssertFalse(harness.socket.joinRoom(roomId: "extra"))
        XCTAssertEqual(harness.roomTokenCalls.count, 200)
    }

    func testLeaveRoomSendsLeaveWithJoinRefAndStopsEvents() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "5")
        harness.socket.leaveRoom(roomId: "5")
        harness.flush()
        let leave = try XCTUnwrap(t.frames(event: "phx_leave", topic: "room:5").last)
        XCTAssertEqual(leave.joinRef, join.joinRef)
        XCTAssertFalse(harness.socket.publishTyping(roomId: "5", isTyping: true))
        harness.pushRoom(t, roomId: "5", joinRef: join.joinRef, event: "typing",
                         payload: ["room_id": 5, "user": "bob@example.com", "payload": "1", "ts": 1_733_000_000_000])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testClearRoomsLeavesAllAndForgetsThem() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "1")
        harness.joinRoomAndReply(t, roomId: "2")
        harness.socket.clearRooms()
        harness.flush()
        XCTAssertEqual(t.frames(event: "phx_leave").count, 2)
        // rooms are not rejoined after a reconnect
        t.simulateClose()
        harness.flush()
        harness.advance(2)
        let second = harness.openAndJoinLatest()
        XCTAssertTrue(second.frames(event: "phx_join").filter { $0.topic.hasPrefix("room:") }.isEmpty)
    }

    func testWantedRoomsAreRejoinedWithNewTokensAfterReconnect() throws {
        let t = harness.connectAndJoin()
        let firstJoin = harness.joinRoomAndReply(t, roomId: "9")
        t.simulateClose()
        harness.flush()
        harness.advance(2)
        let second = harness.openAndJoinLatest()
        let secondJoin = try XCTUnwrap(harness.roomJoinFrame(second, roomId: "9"))
        XCTAssertEqual(harness.roomTokenCalls, ["9", "9"])
        XCTAssertNotEqual(secondJoin.payloadObject["token"] as? String, firstJoin.payloadObject["token"] as? String)
    }

    // MARK: Server side channel events

    func testRoomLeftIsNotRejoined() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        // room_channel.ex:84-88: push room_left %{"room_id" => id}, then the channel stops (phx_close)
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "room_left", payload: ["room_id": 9])
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_close", payload: [String: Any]())
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "typing",
                         payload: ["room_id": 9, "user": "bob@example.com", "payload": "1", "ts": 1_733_000_000_000])
        XCTAssertTrue(recorder.events.isEmpty, "events of a left room are dropped")
        XCTAssertTrue(t.frames(event: "phx_leave", topic: "room:9").isEmpty, "the server already closed it")
        harness.advance(25)
        XCTAssertEqual(harness.roomTokenCalls, ["9"], "no rejoin after room_left")
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))
        // not even after the socket reconnects
        t.simulateClose()
        harness.flush()
        harness.advance(2)
        let second = harness.openAndJoinLatest()
        XCTAssertNil(harness.roomJoinFrame(second, roomId: "9"))
        XCTAssertEqual(harness.roomTokenCalls, ["9"])
    }

    func testRoomLeftFreesTheRoomSlot() {
        let t = harness.connectAndJoin()
        for i in 1...200 { XCTAssertTrue(harness.socket.joinRoom(roomId: "\(i)")) }
        harness.flush()
        XCTAssertFalse(harness.socket.joinRoom(roomId: "201"))
        let join = harness.roomJoinFrame(t, roomId: "1")
        harness.pushRoom(t, roomId: "1", joinRef: join?.joinRef, event: "room_left", payload: ["room_id": 1])
        XCTAssertTrue(harness.socket.joinRoom(roomId: "201"))
    }

    func testExplicitJoinRoomAfterRoomLeftJoinsAgain() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "room_left", payload: ["room_id": 9])
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertEqual(harness.roomTokenCalls, ["9", "9"])
        let rejoin = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9"))
        XCTAssertNotEqual(rejoin.joinRef, join.joinRef)
    }

    func testRoomChannelErrorRejoinsAfterBackoffWithNewToken() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_error", payload: [String: Any]())
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true), "channel is not joined while rejoining")
        XCTAssertEqual(harness.roomTokenCalls.count, 1)
        harness.advance(0.9)
        XCTAssertEqual(harness.roomTokenCalls.count, 1, "waits for the backoff delay")
        harness.advance(0.2)
        XCTAssertEqual(harness.roomTokenCalls, ["9", "9"])
        let rejoin = try XCTUnwrap(t.frames(event: "phx_join", topic: "room:9").last)
        XCTAssertNotEqual(rejoin.joinRef, join.joinRef)
        XCTAssertEqual(rejoin.payloadObject["token"] as? String, "room-token-2")
    }

    func testRoomChannelErrorBackoffGrowsUntilJoinSucceeds() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_error", payload: [String: Any]())
        harness.advance(1.1)                                   // rejoin #1 sent, never answered with ok: error again
        let rejoin1 = try XCTUnwrap(t.frames(event: "phx_join", topic: "room:9").last)
        harness.pushRoom(t, roomId: "9", joinRef: rejoin1.joinRef, event: "phx_error", payload: [String: Any]())
        harness.advance(1.5)
        XCTAssertEqual(harness.roomTokenCalls.count, 2, "second delay is 2 s")
        harness.advance(1)
        XCTAssertEqual(harness.roomTokenCalls.count, 3)
    }

    func testRoomJoinRefusedDoesNotLoop() throws {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        harness.replyError(t, to: try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9")))
        harness.advance(25)
        XCTAssertEqual(harness.roomTokenCalls, ["9"])
        XCTAssertEqual(t.frames(event: "phx_join", topic: "room:9").count, 1)
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))
    }

    func testExplicitJoinRoomRetriesARefusedRoom() throws {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        harness.replyError(t, to: try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9")))
        // right away: not retried (an app re-subscribing its room list often must not cost a
        // room token + join per call for a refused room)
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertEqual(t.frames(event: "phx_join", topic: "room:9").count, 1)
        XCTAssertEqual(harness.roomTokenCalls.count, 1)
        // after the retry interval: retried
        harness.advance(PhoenixSocket.Config().refusedRoomRetryInterval)
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertEqual(t.frames(event: "phx_join", topic: "room:9").count, 2)
    }

    func testServerPhxCloseForgetsTheRoomUntilExplicitJoin() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_close", payload: [String: Any]())
        harness.advance(25)
        XCTAssertEqual(harness.roomTokenCalls, ["9"])
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))
        // not rejoined after a reconnect either
        t.simulateClose()
        harness.flush()
        harness.advance(1.1)
        let second = harness.openAndJoinLatest()
        XCTAssertNil(harness.roomJoinFrame(second, roomId: "9"))
        // only an explicit joinRoom brings it back
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertNotNil(harness.roomJoinFrame(second, roomId: "9"))
    }

    func testPhxCloseOfAnOlderChannelInstanceIsIgnored() throws {
        // after a join timeout the client leaves the old instance; its phx_close must not forget the room
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        let first = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9"))
        harness.advance(10)                                    // join timeout: leave sent, rejoin in 1 s
        harness.pushRoom(t, roomId: "9", joinRef: first.joinRef, event: "phx_close", payload: [String: Any]())
        harness.advance(1.1)
        let second = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9"))
        XCTAssertNotEqual(second.joinRef, first.joinRef, "still wanted: rejoined")
    }

    func testRoomJoinTimeoutSendsLeaveAndRejoins() throws {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        let join = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9"))
        harness.advance(10)                                    // no reply
        XCTAssertEqual(t.frames(event: "phx_leave", topic: "room:9").last?.joinRef, join.joinRef)
        harness.advance(0.9)
        XCTAssertEqual(harness.roomTokenCalls.count, 1, "waits the backoff")
        harness.advance(0.2)
        XCTAssertEqual(harness.roomTokenCalls.count, 2)
        // a late ok for the timed out join is ignored
        harness.replyOk(t, to: join)
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))
    }

    func testRoomJoinTimeoutsAreRetriedWithGrowingBackoffThenGivenUp() throws {
        // Config.maxRoomRejoinAttempts = 6: delays 1, 2, 4, 8, 16, 32 s after each 10 s join timeout
        var config = PhoenixSocket.Config()
        config.heartbeatInterval = 10_000                     // the fake server never answers heartbeats
        let h = PhoenixHarness(config: config)
        let t = h.connectAndJoin()
        XCTAssertTrue(h.socket.joinRoom(roomId: "9"))
        h.flush()
        // each join is sent when its token answer is processed, at the end of an advance
        var expectedCalls = 1
        for delay in [1.0, 2, 4, 8, 16, 32] {
            h.advance(10.1)                                    // join timeout (10 s)
            h.advance(delay - 0.2)
            XCTAssertEqual(h.roomTokenCalls.count, expectedCalls, "waits \(delay) s")
            h.advance(0.2)
            expectedCalls += 1
            XCTAssertEqual(h.roomTokenCalls.count, expectedCalls)
        }
        XCTAssertEqual(t.frames(event: "phx_join", topic: "room:9").count, 7)
        h.advance(10.1)                                        // 7th join times out: given up
        h.advance(120)
        XCTAssertEqual(h.roomTokenCalls.count, 7)
        XCTAssertTrue(h.socket.isConnected)
        XCTAssertFalse(h.socket.publishTyping(roomId: "9", isTyping: true))
        // an explicit joinRoom retries a given up room
        XCTAssertTrue(h.socket.joinRoom(roomId: "9"))
        h.flush()
        XCTAssertEqual(h.roomTokenCalls.count, 8)
    }

    func testSuccessfulRoomJoinResetsTheRejoinBackoff() throws {
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        harness.advance(10)                                    // timeout #1 -> 1 s
        harness.advance(1.1)                                   // join #2 sent at 11.1 s
        harness.advance(10.1)                                  // timeout #2 -> 2 s
        harness.advance(2.1)
        XCTAssertEqual(harness.roomTokenCalls.count, 3)
        let join = try XCTUnwrap(harness.roomJoinFrame(t, roomId: "9"))
        harness.replyOk(t, to: join)                           // joined: counter back to 0
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true))
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_error", payload: [String: Any]())
        harness.advance(0.9)
        XCTAssertEqual(harness.roomTokenCalls.count, 3)
        harness.advance(0.2)
        XCTAssertEqual(harness.roomTokenCalls.count, 4, "1 s again, not 4 s")
    }

    func testExplicitJoinRoomDoesNotSkipARejoinBackoff() {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        harness.pushRoom(t, roomId: "9", joinRef: join.joinRef, event: "phx_error", payload: [String: Any]())
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertEqual(harness.roomTokenCalls.count, 1, "still waiting the backoff")
        harness.advance(1.1)
        XCTAssertEqual(harness.roomTokenCalls.count, 2)
    }

    func testLateRoomTokenOfAnOldSocketIsIgnored() throws {
        harness.captureRoomTokens = true
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        t.simulateClose()
        harness.flush()
        harness.advance(1.1)
        let second = harness.openAndJoinLatest()               // asks room token #1
        XCTAssertEqual(harness.capturedRoomTokens.count, 2)
        harness.answerRoomToken(0, .success("old-room-token"))
        XCTAssertTrue(t.frames(event: "phx_join", topic: "room:9").isEmpty)
        XCTAssertNil(harness.roomJoinFrame(second, roomId: "9"), "late token of the old socket is not used")
        harness.answerRoomToken(1, .success("new-room-token"))
        let join = try XCTUnwrap(harness.roomJoinFrame(second, roomId: "9"))
        XCTAssertEqual(join.payloadObject["token"] as? String, "new-room-token")
        XCTAssertEqual(second.frames(event: "phx_join", topic: "room:9").count, 1)
    }

    func testRoomTokenProviderErrorsAreRetriedThenGivenUp() {
        harness.roomTokenResults = [.failure(PhoenixTestError()), .failure(PhoenixTestError()), .failure(PhoenixTestError())]
        let t = harness.connectAndJoin()
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        harness.advance(2)
        harness.advance(3)
        harness.advance(5)
        XCTAssertEqual(harness.roomTokenCalls.count, 3, "gives up after 3 token failures")
        XCTAssertTrue(t.frames(event: "phx_join", topic: "room:9").isEmpty)
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))
    }

    // MARK: Typing publish

    func testPublishTypingFalseWhenRoomNotJoined() {
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))     // not connected
        let t = harness.connectAndJoin()
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))     // unknown room
        XCTAssertTrue(harness.socket.joinRoom(roomId: "9"))
        harness.flush()
        XCTAssertFalse(harness.socket.publishTyping(roomId: "9", isTyping: true))     // joining, no reply yet
        XCTAssertTrue(typingFrames(t).isEmpty)
    }

    func testPublishTypingSendsStatusOnRoomChannel() throws {
        let t = harness.connectAndJoin()
        let join = harness.joinRoomAndReply(t, roomId: "9")
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true))
        harness.flush()
        let frame = try XCTUnwrap(typingFrames(t).last)
        XCTAssertEqual(frame.topic, "room:9")
        XCTAssertEqual(frame.joinRef, join.joinRef)
        XCTAssertNotNil(frame.ref)
        XCTAssertEqual(status(frame), 1)
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))
        harness.flush()
        XCTAssertEqual(status(try XCTUnwrap(typingFrames(t).last)), 0)
    }

    func testTypingBurstOfThreeThenThrottled() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true)) }
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 3)
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true), "accepted but not sent")
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 3)
    }

    func testTypingRefillsOneTokenEveryRefillPeriodStayingUnderTheGatewayLimit() {
        // the gateway allows 1/s with burst 3 (room_channel.ex): the client refills a bit slower
        let period = 1 / PhoenixSocket.Config().typingRefillPerSecond
        XCTAssertGreaterThan(period, 1)
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        harness.flush()
        harness.advance(1.0)   // 1 s is enough for the gateway, not for the client
        _ = harness.socket.publishTyping(roomId: "9", isTyping: true)
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 3)
        harness.advance(period - 1.0)
        _ = harness.socket.publishTyping(roomId: "9", isTyping: true)
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 4)
        _ = harness.socket.publishTyping(roomId: "9", isTyping: true)
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 4)
        harness.advance(period)
        _ = harness.socket.publishTyping(roomId: "9", isTyping: true)
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 5)
    }

    func testDeniedStopIsSentAsSoonAsATokenIsAvailable() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))
        harness.flush()
        XCTAssertEqual(typingFrames(t).count, 3, "stop denied right now")
        harness.advance(0.9)
        XCTAssertEqual(typingFrames(t).count, 3)
        harness.advance(0.2)
        let frames = typingFrames(t)
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(status(frames[3]), 0, "trailing stop")
        harness.advance(5)
        XCTAssertEqual(typingFrames(t).count, 4, "stop is sent once")
    }

    func testNewStartSupersedesPendingStop() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        _ = harness.socket.publishTyping(roomId: "9", isTyping: false)     // denied, pending
        _ = harness.socket.publishTyping(roomId: "9", isTyping: true)      // denied, user is typing again
        harness.advance(5)
        XCTAssertEqual(typingFrames(t).count, 3, "no stale stop is sent while the user keeps typing")
    }

    func testPendingStopIsDroppedWhenTheSocketReconnects() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        _ = harness.socket.publishTyping(roomId: "9", isTyping: false)
        t.simulateClose()
        harness.flush()
        harness.advance(2)
        let second = harness.openAndJoinLatest()
        harness.advance(5)
        XCTAssertTrue(typingFrames(second).isEmpty)
        XCTAssertEqual(typingFrames(t).count, 3)
    }

    func testLeaveRoomDropsAPendingThrottledStop() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))   // denied, pending
        harness.socket.leaveRoom(roomId: "9")
        harness.flush()
        harness.advance(5)
        XCTAssertEqual(typingFrames(t).count, 3, "no typing frame after leave")
        XCTAssertEqual(t.frames(event: "phx_leave", topic: "room:9").count, 1)
    }

    func testClearRoomsDropsPendingStops() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "9", isTyping: true) }
        _ = harness.socket.publishTyping(roomId: "9", isTyping: false)
        harness.socket.clearRooms()
        harness.flush()
        harness.advance(5)
        XCTAssertEqual(typingFrames(t).count, 3)
    }

    private func replyRateLimited(_ t: FakePhoenixTransport, to frame: PhoenixFrame) {
        // room_channel.ex:74-76: {:reply, {:error, %{reason: "rate_limited"}}}
        harness.replyError(t, to: frame, reason: "rate_limited")
    }

    func testStopRefusedByTheGatewayIsSentAgain() throws {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true))
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))
        harness.flush()
        let stop = try XCTUnwrap(typingFrames(t).last)
        XCTAssertEqual(status(stop), 0)
        replyRateLimited(t, to: stop)
        harness.advance(0.9)
        XCTAssertEqual(typingFrames(t).count, 2, "waits at least one refill period")
        harness.advance(0.2)
        let frames = typingFrames(t)
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(status(frames[2]), 0, "stop sent again so typing does not stick")
        XCTAssertNotEqual(frames[2].ref, stop.ref)
    }

    func testRefusedStopRetriesAreBounded() throws {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))
        harness.flush()
        for _ in 0..<5 {
            replyRateLimited(t, to: try XCTUnwrap(typingFrames(t).last))
            harness.advance(1.1)
        }
        XCTAssertEqual(typingFrames(t).count, 4, "1 stop + 3 retries")
    }

    func testRefusedStartIsNotRetried() throws {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true))
        harness.flush()
        replyRateLimited(t, to: try XCTUnwrap(typingFrames(t).last))
        harness.advance(5)
        XCTAssertEqual(typingFrames(t).count, 1)
    }

    func testStartAfterARefusedStopCancelsTheRetry() throws {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "9")
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: false))
        harness.flush()
        replyRateLimited(t, to: try XCTUnwrap(typingFrames(t).last))
        XCTAssertTrue(harness.socket.publishTyping(roomId: "9", isTyping: true))
        harness.advance(5)
        let frames = typingFrames(t)
        XCTAssertEqual(frames.map { status($0) ?? -1 }, [0, 1], "no stale stop after the user typed again")
    }

    func testTypingThrottleIsPerRoom() {
        let t = harness.connectAndJoin()
        harness.joinRoomAndReply(t, roomId: "1")
        harness.joinRoomAndReply(t, roomId: "2")
        for _ in 0..<3 { _ = harness.socket.publishTyping(roomId: "1", isTyping: true) }
        XCTAssertTrue(harness.socket.publishTyping(roomId: "2", isTyping: true))
        harness.flush()
        XCTAssertEqual(typingFrames(t).filter { $0.topic == "room:2" }.count, 1)
    }
}
