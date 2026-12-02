//
//  PhoenixFrameTests.swift
//  QiscusRealtimeTests
//

import XCTest
@testable import QiscusRealtime

class PhoenixFrameTests: XCTestCase {

    private func jsonArray(_ text: String) throws -> [Any] {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [])
        return try XCTUnwrap(object as? [Any])
    }

    // MARK: Encode

    func testEncodeJoinFrame() throws {
        let frame = PhoenixFrame(joinRef: "1", ref: "1", topic: "user:me", event: "phx_join", payload: [String: Any]())
        let array = try jsonArray(try frame.encode())
        XCTAssertEqual(array.count, 5)
        XCTAssertEqual(array[0] as? String, "1")
        XCTAssertEqual(array[1] as? String, "1")
        XCTAssertEqual(array[2] as? String, "user:me")
        XCTAssertEqual(array[3] as? String, "phx_join")
        XCTAssertEqual((array[4] as? [String: Any])?.count, 0)
    }

    func testEncodeHeartbeatHasNullJoinRef() throws {
        let frame = PhoenixFrame(joinRef: nil, ref: "7", topic: "phoenix", event: "heartbeat", payload: [String: Any]())
        let text = try frame.encode()
        XCTAssertTrue(text.hasPrefix("[null,\"7\","), text)
        let array = try jsonArray(text)
        XCTAssertTrue(array[0] is NSNull)
        XCTAssertEqual(array[1] as? String, "7")
    }

    func testEncodeRoomJoinCarriesToken() throws {
        let frame = PhoenixFrame(joinRef: "2", ref: "2", topic: "room:42", event: "phx_join", payload: ["token": "abc"])
        let decoded = try PhoenixFrame.decode(try frame.encode())
        XCTAssertEqual(decoded.topic, "room:42")
        XCTAssertEqual(decoded.payloadObject["token"] as? String, "abc")
    }

    func testEncodeTypingStatusIsNumber() throws {
        let frame = PhoenixFrame(joinRef: "2", ref: "9", topic: "room:42", event: "typing", payload: ["status": 1])
        let decoded = try PhoenixFrame.decode(try frame.encode())
        XCTAssertEqual(decoded.payloadObject["status"] as? Int, 1)
    }

    func testEncodeRoundTripKeepsAllFields() throws {
        let frame = PhoenixFrame(joinRef: "3", ref: "4", topic: "room:1", event: "typing", payload: ["status": 0])
        let decoded = try PhoenixFrame.decode(try frame.encode())
        XCTAssertEqual(decoded.joinRef, "3")
        XCTAssertEqual(decoded.ref, "4")
        XCTAssertEqual(decoded.topic, "room:1")
        XCTAssertEqual(decoded.event, "typing")
    }

    // MARK: Decode

    func testDecodeReply() throws {
        let frame = try PhoenixFrame.decode("[\"1\",\"1\",\"user:me\",\"phx_reply\",{\"status\":\"ok\",\"response\":{}}]")
        XCTAssertEqual(frame.joinRef, "1")
        XCTAssertEqual(frame.ref, "1")
        XCTAssertEqual(frame.topic, "user:me")
        XCTAssertEqual(frame.event, "phx_reply")
        XCTAssertEqual(frame.payloadObject["status"] as? String, "ok")
        XCTAssertNotNil(frame.payloadObject["response"] as? [String: Any])
    }

    func testDecodeServerEventWithNullRefs() throws {
        let text = "[null,null,\"user:me\",\"message\",{\"payload\":\"{\\\"id\\\":1}\",\"ts\":1700000000}]"
        let frame = try PhoenixFrame.decode(text)
        XCTAssertNil(frame.joinRef)
        XCTAssertNil(frame.ref)
        XCTAssertEqual(frame.event, "message")
        XCTAssertEqual(frame.payloadObject["payload"] as? String, "{\"id\":1}")
    }

    func testDecodeHeartbeatReply() throws {
        let frame = try PhoenixFrame.decode("[null,\"5\",\"phoenix\",\"phx_reply\",{\"status\":\"ok\",\"response\":{}}]")
        XCTAssertNil(frame.joinRef)
        XCTAssertEqual(frame.ref, "5")
        XCTAssertEqual(frame.topic, "phoenix")
    }

    func testDecodeNumericRefsAreTolerated() throws {
        let frame = try PhoenixFrame.decode("[1,2,\"room:1\",\"read\",{}]")
        XCTAssertEqual(frame.joinRef, "1")
        XCTAssertEqual(frame.ref, "2")
    }

    func testDecodeNonObjectPayloadIsKept() throws {
        let frame = try PhoenixFrame.decode("[null,null,\"room:1\",\"typing\",\"1\"]")
        XCTAssertEqual(frame.payload as? String, "1")
        XCTAssertTrue(frame.payloadObject.isEmpty)
    }

    func testDecodeUnicodePayload() throws {
        let frame = try PhoenixFrame.decode("[null,null,\"user:me\",\"message\",{\"payload\":\"halo \\u00e9 \u{1F600}\"}]")
        XCTAssertEqual(frame.payloadObject["payload"] as? String, "halo \u{00e9} \u{1F600}")
    }

    // MARK: Malformed

    func testDecodeRejectsNotJSON() {
        XCTAssertThrowsError(try PhoenixFrame.decode("not json")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .notJSON)
        }
        XCTAssertThrowsError(try PhoenixFrame.decode(""))
    }

    func testDecodeRejectsObject() {
        XCTAssertThrowsError(try PhoenixFrame.decode("{\"topic\":\"x\"}")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .notFiveElementArray)
        }
    }

    func testDecodeRejectsWrongArrayLength() {
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,null,\"t\",\"e\"]")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .notFiveElementArray)
        }
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,null,\"t\",\"e\",{},{}]"))
    }

    func testDecodeRejectsBadTopicOrEvent() {
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,null,1,\"e\",{}]")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .invalidField("topic"))
        }
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,null,\"t\",null,{}]")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .invalidField("event"))
        }
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,null,\"\",\"e\",{}]"))
    }

    func testDecodeRejectsBadRefs() {
        XCTAssertThrowsError(try PhoenixFrame.decode("[{},null,\"t\",\"e\",{}]")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .invalidField("join_ref"))
        }
        XCTAssertThrowsError(try PhoenixFrame.decode("[null,true,\"t\",\"e\",{}]")) { error in
            XCTAssertEqual(error as? PhoenixFrame.FrameError, .invalidField("ref"))
        }
    }

    // MARK: Payload helpers

    func testPayloadStringIsTolerant() {
        XCTAssertEqual(PhoenixPayload.string("abc"), "abc")
        XCTAssertEqual(PhoenixPayload.string(NSNumber(value: 12)), "12")
        XCTAssertEqual(PhoenixPayload.string(NSNumber(value: true)), "true")
        XCTAssertEqual(PhoenixPayload.string(["a": 1]), "{\"a\":1}")
        XCTAssertNil(PhoenixPayload.string(nil))
        XCTAssertNil(PhoenixPayload.string(NSNull()))
    }

    func testIsTypingMirrorsMqtt() {
        XCTAssertTrue(PhoenixPayload.isTyping("1"))
        XCTAssertFalse(PhoenixPayload.isTyping("0"))
        XCTAssertFalse(PhoenixPayload.isTyping("true"))   // MQTT: Int("true") is nil -> 0
        XCTAssertFalse(PhoenixPayload.isTyping(""))
        XCTAssertTrue(PhoenixPayload.isTyping(NSNumber(value: 1)))
        XCTAssertFalse(PhoenixPayload.isTyping(NSNumber(value: 0)))
        XCTAssertTrue(PhoenixPayload.isTyping(NSNumber(value: true)))
        XCTAssertFalse(PhoenixPayload.isTyping(NSNumber(value: false)))
        XCTAssertFalse(PhoenixPayload.isTyping(nil))
    }
}
