//
//  PhoenixFrame.swift
//  QiscusRealtime
//
//  Phoenix Channels serializer v2.0.0 frame: [join_ref, ref, topic, event, payload]
//

import Foundation

enum PhoenixTopic {
    static let userMe = "user:me"
    static let heartbeat = "phoenix"
    static let roomPrefix = "room:"

    static func room(_ roomId: String) -> String {
        return roomPrefix + roomId
    }
}

enum PhoenixEvent {
    // protocol events
    static let join = "phx_join"
    static let leave = "phx_leave"
    static let reply = "phx_reply"
    static let error = "phx_error"
    static let close = "phx_close"
    static let heartbeat = "heartbeat"
    // user:me events
    static let message = "message"
    static let messageUpdated = "message_updated"
    static let notification = "notification"
    static let transportChanged = "transport_changed"
    static let resync = "resync"
    // room:<id> events
    static let delivered = "delivered"
    static let read = "read"
    static let typing = "typing"
    static let roomTyping = "room_typing"
    static let roomLeft = "room_left"
}

struct PhoenixFrame {
    let joinRef: String?
    let ref: String?
    let topic: String
    let event: String
    /// Any JSON value. Usually an object.
    let payload: Any

    /// Gateway limit for a single frame (qismo-realtime endpoint.ex max_frame_size: 64_000).
    static let maxFrameBytes = 64_000

    enum FrameError: Error, Equatable {
        case notUTF8
        case notJSON
        case notFiveElementArray
        case invalidField(String)
        case encodingFailed
    }

    init(joinRef: String?, ref: String?, topic: String, event: String, payload: Any) {
        self.joinRef = joinRef
        self.ref = ref
        self.topic = topic
        self.event = event
        self.payload = payload
    }

    /// Payload as JSON object, empty dictionary when payload is not an object.
    var payloadObject: [String: Any] {
        return payload as? [String: Any] ?? [:]
    }

    func encode() throws -> String {
        let array: [Any] = [
            joinRef.map { $0 as Any } ?? NSNull(),
            ref.map { $0 as Any } ?? NSNull(),
            topic,
            event,
            payload,
        ]
        guard JSONSerialization.isValidJSONObject(array),
              let data = try? JSONSerialization.data(withJSONObject: array, options: []),
              let text = String(data: data, encoding: .utf8) else {
            throw FrameError.encodingFailed
        }
        return text
    }

    static func decode(_ text: String) throws -> PhoenixFrame {
        guard let data = text.data(using: .utf8) else { throw FrameError.notUTF8 }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> PhoenixFrame {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw FrameError.notJSON
        }
        guard let array = object as? [Any], array.count == 5 else {
            throw FrameError.notFiveElementArray
        }
        let joinRef = try decodeRef(array[0], name: "join_ref")
        let ref = try decodeRef(array[1], name: "ref")
        guard let topic = array[2] as? String, !topic.isEmpty else { throw FrameError.invalidField("topic") }
        guard let event = array[3] as? String, !event.isEmpty else { throw FrameError.invalidField("event") }
        return PhoenixFrame(joinRef: joinRef, ref: ref, topic: topic, event: event, payload: array[4])
    }

    /// join_ref and ref are strings or null. Numbers are tolerated and converted to strings.
    private static func decodeRef(_ value: Any, name: String) throws -> String? {
        if value is NSNull { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber, !PhoenixPayload.isBoolean(number) {
            return PhoenixPayload.string(from: number)
        }
        throw FrameError.invalidField(name)
    }
}
