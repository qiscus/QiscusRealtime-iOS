//
//  PhoenixEventMappingTests.swift
//  QiscusRealtimeTests
//
//  Gateway events -> QiscusRealtimeDelegate, compared with what MqttClient delivers for the MQTT topics.
//

import XCTest
@testable import QiscusRealtime

class PhoenixEventMappingTests: XCTestCase {
    private var harness: PhoenixHarness!
    private var transport: FakePhoenixTransport!
    private var recorder: PhoenixRecorder { return harness.recorder }

    override func setUp() {
        super.setUp()
        harness = PhoenixHarness(userEmail: "me@example.com")
        transport = harness.connectAndJoin()
    }

    override func tearDown() {
        harness = nil
        transport = nil
        super.tearDown()
    }

    private let ts = 1_733_000_000_000   // ms, like the gateway's "ts"

    /// delivered/read/typing wire shape (room_channel.ex): room_id is a JSON number, user is the email
    /// from the MQTT topic r/<room>/<room>/<user>/x, payload is the string MQTT carried.
    private func roomPayload(roomId: Any = 55, user: String, payload: Any) -> [String: Any] {
        return ["room_id": roomId, "user": user, "payload": payload, "ts": ts]
    }

    /// room_typing wire shape: no user.
    private func roomTypingPayload(_ payload: Any) -> [String: Any] {
        return ["room_id": 55, "payload": payload, "ts": ts]
    }

    /// user:me control events carry their data as a JSON STRING in "payload".
    private func controlPayload(_ inner: [String: Any]) -> [String: Any] {
        let data = try! JSONSerialization.data(withJSONObject: inner, options: [.sortedKeys])
        return ["payload": String(data: data, encoding: .utf8)!, "ts": ts]
    }

    private func joinRoom55() -> PhoenixFrame {
        return harness.joinRoomAndReply(transport, roomId: "55")
    }

    // MARK: user:me

    func testMessageIsDeliveredAsIs() {
        let inner = "{\"id\":10,\"message\":\"hi\"}"
        harness.pushUser(transport, event: "message", payload: ["payload": inner, "ts": ts])
        XCTAssertEqual(recorder.events, ["message|\(inner)"])
    }

    func testMessageUpdatedIsDeliveredAsIs() {
        let inner = "{\"id\":10,\"status\":\"updated\"}"
        harness.pushUser(transport, event: "message_updated", payload: ["payload": inner, "ts": ts])
        XCTAssertEqual(recorder.events, ["updated|\(inner)"])
    }

    func testMessageWithoutPayloadIsIgnored() {
        harness.pushUser(transport, event: "message", payload: ["ts": ts])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testNotificationClearRoomMapsToRoomDelete() {
        let inner = "{\"action_topic\":\"clear_room\",\"payload\":{\"actor\":{\"id\":\"1\",\"email\":\"a@b.c\",\"name\":\"A\"},\"data\":{\"deleted_rooms\":[{\"id_str\":\"55\"},{\"id_str\":\"\"},{\"id_str\":\"56\"}]}}}"
        harness.pushUser(transport, event: "notification", payload: ["payload": inner, "ts": ts])
        XCTAssertEqual(recorder.events, ["roomDelete|55|\(inner)", "roomDelete|56|\(inner)"])
    }

    func testNotificationDeleteMessageMapsToDeletedStatus() {
        let inner = "{\"action_topic\":\"delete_message\",\"payload\":{\"actor\":{\"id\":\"1\",\"email\":\"a@b.c\",\"name\":\"A\"},\"data\":{\"is_hard_delete\":true,\"deleted_messages\":[{\"room_id\":\"9\",\"message_unique_ids\":[\"u1\",\"u2\"]}]}}}"
        harness.pushUser(transport, event: "notification", payload: ["payload": inner, "ts": ts])
        XCTAssertEqual(recorder.events, ["status|9||u1|deleted|", "status|9||u2|deleted|"])
    }

    func testNotificationWithUnknownContentProducesNothing() {
        harness.pushUser(transport, event: "notification", payload: ["payload": "{\"action_topic\":\"other\"}", "ts": ts])
        harness.pushUser(transport, event: "notification", payload: ["payload": "garbage", "ts": ts])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testUnknownUserEventIsIgnored() {
        harness.pushUser(transport, event: "something_new", payload: ["payload": "x"])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testEventWithNullJoinRefIsAccepted() {
        // fastlane broadcasts carry a null join_ref
        harness.push(transport, joinRef: nil, topic: "user:me", event: "message", payload: ["payload": "{}"])
        XCTAssertEqual(recorder.events, ["message|{}"])
    }

    func testEventWithStaleJoinRefIsIgnored() {
        harness.push(transport, joinRef: "999", topic: "user:me", event: "message", payload: ["payload": "{}"])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testMalformedFrameIsIgnored() {
        transport.simulateText("garbage")
        harness.flush()
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertTrue(harness.socket.isConnected)
    }

    // MARK: room events

    func testDeliveredAndReadMapToMessageStatus() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "delivered",
                         payload: roomPayload(user: "bob@example.com", payload: "12:abc-unique"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "bob@example.com", payload: "12:abc-unique"))
        XCTAssertEqual(recorder.events, ["status|55|12|abc-unique|delivered|bob@example.com",
                                         "status|55|12|abc-unique|read|bob@example.com"])
    }

    func testDeliveredAndReadFromOwnEmailAreIgnored() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "delivered",
                         payload: roomPayload(user: "me@example.com", payload: "12:abc"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "me@example.com", payload: "12:abc"))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testStatusWithMissingPartsIsIgnoredLikeMqtt() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "bob@example.com", payload: "12:"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "bob@example.com", payload: ":abc"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "", payload: "12:abc"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: ["user": "bob@example.com", "ts": ts])
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testStatusPayloadWithoutSeparatorUsesSameIdTwiceLikeMqtt() {
        // MqttClient: "12".components(separatedBy: ":") -> first and last are both "12"
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "read",
                         payload: roomPayload(user: "bob@example.com", payload: "12"))
        XCTAssertEqual(recorder.events, ["status|55|12|12|read|bob@example.com"])
    }

    func testTypingMapsOneAndZero() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(user: "bob@example.com", payload: "1"))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(user: "bob@example.com", payload: "0"))
        XCTAssertEqual(recorder.events, ["typing|true|55|bob@example.com", "typing|false|55|bob@example.com"])
    }

    func testTypingToleratesNumberAndBoolPayloads() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(user: "bob@example.com", payload: 1))
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(user: "bob@example.com", payload: false))
        XCTAssertEqual(recorder.events, ["typing|true|55|bob@example.com", "typing|false|55|bob@example.com"])
    }

    func testTypingFromOwnEmailIsIgnored() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(user: "me@example.com", payload: "1"))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testRoomTypingMapsToUserAI() {
        // MqttClient r/<room>/typing -> didReceiveUserAI(roomId:data:) with the raw payload, no own-email filter
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "room_typing",
                         payload: roomTypingPayload("{\"status\":\"typing\"}"))
        XCTAssertEqual(recorder.events, ["ai|55|{\"status\":\"typing\"}"])
    }

    func testRoomTypingObjectPayloadBecomesJSONString() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "room_typing",
                         payload: roomTypingPayload(["status": "typing"]))
        XCTAssertEqual(recorder.events, ["ai|55|{\"status\":\"typing\"}"])
    }

    func testStringRoomIdIsAlsoAccepted() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: roomPayload(roomId: "55", user: "bob@example.com", payload: "1"))
        XCTAssertEqual(recorder.events, ["typing|true|55|bob@example.com"])
    }

    func testMissingRoomIdFallsBackToTopic() {
        let join = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: join.joinRef, event: "typing",
                         payload: ["user": "bob@example.com", "payload": "1"])
        XCTAssertEqual(recorder.events, ["typing|true|55|bob@example.com"])
    }

    func testRoomEventsForUnknownRoomAreIgnored() {
        harness.pushRoom(transport, roomId: "77", joinRef: nil, event: "typing",
                         payload: roomPayload(roomId: 77, user: "bob@example.com", payload: "1"))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testRoomEventWithStaleJoinRefIsIgnored() {
        _ = joinRoom55()
        harness.pushRoom(transport, roomId: "55", joinRef: "999", event: "typing",
                         payload: roomPayload(user: "bob@example.com", payload: "1"))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    // MARK: resync and transport_changed

    func testResyncJitterIsReadFromTheInnerPayloadString() {
        // feed.ex:150-159: {"payload": "{\"jitter_ms\":10000,\"reason\":\"feed_lost\"}", "ts"}
        // harness random picks the upper bound: 10 s
        harness.pushUser(transport, event: "resync", payload: controlPayload(["reason": "feed_lost", "jitter_ms": 10000]))
        harness.advance(9.9)
        XCTAssertEqual(recorder.resyncCount, 0)
        harness.advance(0.2)
        XCTAssertEqual(recorder.resyncCount, 1)
        harness.advance(20)
        XCTAssertEqual(recorder.resyncCount, 1, "notified once")
    }

    func testResyncWithoutJitterSyncsRightAway() {
        // sdk-api pubsub/routing.go:595-600: jitter_ms is omitempty
        harness.pushUser(transport, event: "resync", payload: controlPayload(["reason": "dropped"]))
        harness.advance(0.001)
        XCTAssertEqual(recorder.resyncCount, 1)
    }

    func testResyncIgnoresATopLevelJitter() {
        // jitter_ms lives inside the inner string only; a top-level value is not part of the contract
        harness.pushUser(transport, event: "resync", payload: ["payload": "{\"reason\":\"x\"}", "jitter_ms": 8000, "ts": ts])
        harness.advance(0.001)
        XCTAssertEqual(recorder.resyncCount, 1)
    }

    func testResyncJitterIsCappedAtSixtySeconds() {
        harness.pushUser(transport, event: "resync", payload: controlPayload(["reason": "x", "jitter_ms": 3_600_000]))
        harness.advance(30.5)                              // heartbeat 1 sent at 30 s: answer it to stay up
        harness.push(transport, joinRef: nil, ref: transport.frames(event: "heartbeat").last?.ref, topic: "phoenix",
                     event: "phx_reply", payload: ["status": "ok", "response": [String: Any]()])
        harness.advance(29)                                // 59.5 s
        XCTAssertEqual(recorder.resyncCount, 0)
        harness.advance(1)                                 // 60.5 s
        XCTAssertEqual(recorder.resyncCount, 1)
        XCTAssertTrue(harness.socket.isConnected)
    }

    func testResyncBurstIsCoalesced() {
        harness.pushUser(transport, event: "resync", payload: controlPayload(["reason": "a", "jitter_ms": 1000]))
        harness.pushUser(transport, event: "resync", payload: controlPayload(["reason": "b", "jitter_ms": 1000]))
        harness.advance(2)
        XCTAssertEqual(recorder.resyncCount, 1)
    }

    func testTransportChangedReadsTransportFromTheInnerStringAndWaitsOwnJitter() {
        // sdk-api realtime.go:449-454: no jitter on the wire, the client waits random 0...5000 ms (upper bound here)
        harness.pushUser(transport, event: "transport_changed",
                         payload: controlPayload(["transport": "both", "previous": "mqtt", "realtime_url": "wss://rt.example.com"]))
        harness.advance(4.9)
        XCTAssertTrue(recorder.transportChanges.isEmpty)
        harness.advance(0.2)
        XCTAssertEqual(recorder.transportChanges, ["both"])
    }

    func testTransportChangedIgnoresAJitterInThePayload() {
        harness.pushUser(transport, event: "transport_changed",
                         payload: controlPayload(["transport": "phoenix", "previous": "both", "jitter_ms": 100]))
        harness.advance(0.2)
        XCTAssertTrue(recorder.transportChanges.isEmpty, "own 0...5000 ms jitter, not the payload's")
        harness.advance(5)
        XCTAssertEqual(recorder.transportChanges, ["phoenix"])
    }

    func testTransportChangedWithUnreadablePayloadStillNotifies() {
        harness.pushUser(transport, event: "transport_changed", payload: ["payload": "not json", "ts": ts])
        harness.advance(5.1)
        XCTAssertEqual(recorder.transportChanges.count, 1)
        XCTAssertNil(recorder.transportChanges[0])
    }

    func testStaleOwnerCallbackOfAnEarlierSessionIsDropped() {
        // a resync notification still queued for delivery (main queue) when the owner disconnects and reconnects
        let h = PhoenixHarness(deferDelivery: true)
        let t = h.connectAndJoin()
        h.runDeliveries()
        XCTAssertEqual(h.recorder.joinedCount, 1)
        h.pushUser(t, event: "resync", payload: controlPayload(["reason": "x"]))
        h.advance(0.001)                                   // resync notification queued, not yet delivered
        h.socket.disconnect()
        h.connect()
        h.runDeliveries()
        XCTAssertEqual(h.recorder.resyncCount, 0, "queued before the disconnect: dropped")
    }

    // MARK: connection state

    func testConnectionStatesAndUserJoinedNotification() {
        XCTAssertEqual(recorder.states, [.connecting, .connected])
        XCTAssertEqual(recorder.joinedCount, 1)
    }

    func testDisconnectReportsStateAndError() {
        transport.simulateClose(error: PhoenixTestError())
        harness.flush()
        XCTAssertEqual(recorder.states, [.connecting, .connected, .disconnected])
        XCTAssertEqual(recorder.disconnectCount, 1)
    }
}
