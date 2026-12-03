//
//  PhoenixEventMapper.swift
//  QiscusRealtime
//
//  Maps gateway events onto QiscusRealtimeDelegate with the same values MqttClient produces
//  for the equivalent MQTT topics. Delegate calls are made through `deliver` (main queue by default).
//

import Foundation

final class PhoenixEventMapper {
    let userEmail: String
    private let realtimeDelegate: () -> QiscusRealtimeDelegate?
    private let phoenixDelegate: () -> QiscusPhoenixDelegate?
    private let deliver: (@escaping () -> Void) -> Void

    init(userEmail: String,
         realtimeDelegate: @escaping () -> QiscusRealtimeDelegate?,
         phoenixDelegate: @escaping () -> QiscusPhoenixDelegate?,
         deliver: @escaping (@escaping () -> Void) -> Void) {
        self.userEmail = userEmail
        self.realtimeDelegate = realtimeDelegate
        self.phoenixDelegate = phoenixDelegate
        self.deliver = deliver
    }

    // MARK: Session generation

    private let generationLock = NSLock()
    private var generation = 0
    private var sessionActive = false

    // Owner callbacks (QiscusPhoenixDelegate) carry the generation they were queued in and are dropped when
    // it changed by the time they run. connect()/disconnect() call these on the CALLER's thread, before their
    // work reaches the socket queue, so a callback already queued on main for an earlier session can never
    // win the race against the owner's own connect()/disconnect().

    /// connect(): a new generation unless a session is already active (connect is idempotent and must not
    /// drop the callbacks of the running session).
    func beginSessionIfNeeded() {
        generationLock.lock()
        if !sessionActive {
            sessionActive = true
            generation += 1
        }
        generationLock.unlock()
    }

    /// disconnect(): everything queued so far is stale.
    func endSession() {
        generationLock.lock()
        sessionActive = false
        generation += 1
        generationLock.unlock()
    }

    /// The client stopped by itself (fallback): its own fallback callback stays current, the next
    /// connect() starts a new generation.
    func markSessionStopped() {
        generationLock.lock()
        sessionActive = false
        generationLock.unlock()
    }

    private var currentGeneration: Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    private func deliverToOwner(_ call: @escaping (QiscusPhoenixDelegate) -> Void) {
        let expected = currentGeneration
        deliver { [weak self, phoenixDelegate] in
            guard let self = self, self.currentGeneration == expected, let owner = phoenixDelegate() else { return }
            call(owner)
        }
    }

    // MARK: Connection and owner notifications

    func notifyConnectionState(_ state: QiscusRealtimeConnectionState) {
        deliver { [realtimeDelegate] in
            realtimeDelegate()?.connectionState(change: state)
        }
    }

    func notifyDisconnect(_ error: Error?) {
        deliver { [realtimeDelegate] in
            realtimeDelegate()?.disconnect(withError: error)
        }
    }

    func notifyUserChannelJoined() {
        deliverToOwner { $0.phoenixUserChannelJoined() }
    }

    func notifyResyncRequested() {
        deliverToOwner { $0.phoenixResyncRequested() }
    }

    func notifyTransportChanged(_ transport: String?) {
        deliverToOwner { $0.phoenixTransportChanged(transport: transport) }
    }

    func notifyFallback(reason: String) {
        deliverToOwner { $0.phoenixDidFallback(reason: reason) }
    }

    // MARK: user:me events

    /// Handles message, message_updated and notification. Returns false for other events.
    @discardableResult
    func handleUserEvent(_ event: String, payload: [String: Any]) -> Bool {
        switch event {
        case PhoenixEvent.message:
            guard let inner = PhoenixPayload.string(payload["payload"]) else {
                QRLogger.debugPrint("phoenix \(event) without payload")
                return true
            }
            deliver { [realtimeDelegate] in realtimeDelegate()?.didReceiveMessage(data: inner) }
            return true
        case PhoenixEvent.messageUpdated:
            guard let inner = PhoenixPayload.string(payload["payload"]) else {
                QRLogger.debugPrint("phoenix \(event) without payload")
                return true
            }
            deliver { [realtimeDelegate] in realtimeDelegate()?.didReceiveUpdatedMessage(data: inner) }
            return true
        case PhoenixEvent.notification:
            guard let inner = PhoenixPayload.string(payload["payload"]) else {
                QRLogger.debugPrint("phoenix \(event) without payload")
                return true
            }
            let actions = PhoenixEventMapper.notificationActions(from: inner)
            if actions.isEmpty { return true }
            deliver { [realtimeDelegate] in
                guard let delegate = realtimeDelegate() else { return }
                for action in actions {
                    switch action {
                    case .roomDeleted(let roomId):
                        delegate.didReceiveRoomDelete(roomID: roomId, data: inner)
                    case .messageDeleted(let roomId, let uniqueId):
                        delegate.didReceiveMessageStatus(roomId: roomId, commentId: "", commentUniqueId: uniqueId, Status: .deleted, userEmail: "")
                    }
                }
            }
            return true
        default:
            return false
        }
    }

    enum NotificationAction: Equatable {
        case roomDeleted(roomId: String)
        case messageDeleted(roomId: String, uniqueId: String)
    }

    /// Same decisions as MqttClient for the `/n` topic: a payload that decodes as `delete_message`
    /// produces deleted message statuses, everything else is treated as `clear_room`.
    static func notificationActions(from payload: String) -> [NotificationAction] {
        guard let data = payload.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        if let json = try? decoder.decode(PayloadNotification.self, from: data), json.actionTopic == "delete_message" {
            var actions: [NotificationAction] = []
            for room in json.payload.data.deletedMessages {
                for id in room.messageUniqueIDS {
                    actions.append(.messageDeleted(roomId: room.roomID, uniqueId: id))
                }
            }
            return actions
        }
        guard let json = try? decoder.decode(PayloadNotificationDeleteRooms.self, from: data),
              json.actionTopic == "clear_room" else {
            return []
        }
        return json.payload.data.deletedRooms.filter { !$0.roomId.isEmpty }.map { .roomDeleted(roomId: $0.roomId) }
    }

    // MARK: room:<id> events

    /// Handles delivered, read, typing and room_typing. Returns false for other events.
    /// Events from the user's own email are ignored (typing, read, delivered), the intent of MqttClient's
    /// "ignore by sender". Note: MqttClient compares with its broker username (usernameMQTT), which is not
    /// always the email, so over MQTT own events can get through; Phoenix compares with the email.
    @discardableResult
    func handleRoomEvent(_ event: String, topicRoomId: String, payload: [String: Any]) -> Bool {
        let roomId: String = {
            if let value = PhoenixPayload.string(payload["room_id"]), !value.isEmpty { return value }
            return topicRoomId
        }()
        let user = PhoenixPayload.string(payload["user"]) ?? ""
        switch event {
        case PhoenixEvent.typing:
            if user == userEmail { return true }
            let isTyping = PhoenixPayload.isTyping(payload["payload"])
            deliver { [realtimeDelegate] in
                realtimeDelegate()?.didReceiveUser(typing: isTyping, roomId: roomId, userEmail: user)
            }
            return true
        case PhoenixEvent.roomTyping:
            let data = PhoenixPayload.string(payload["payload"]) ?? ""
            deliver { [realtimeDelegate] in
                realtimeDelegate()?.didReceiveUserAI(roomId: roomId, data: data)
            }
            return true
        case PhoenixEvent.delivered, PhoenixEvent.read:
            if user == userEmail { return true }
            let inner = PhoenixPayload.string(payload["payload"]) ?? ""
            let ids = inner.components(separatedBy: ":")
            let commentId = ids.first ?? ""
            let uniqueId = ids.last ?? ""
            if roomId.isEmpty || commentId.isEmpty || uniqueId.isEmpty || user.isEmpty { return true }
            let status: MessageStatus = event == PhoenixEvent.read ? .read : .delivered
            deliver { [realtimeDelegate] in
                realtimeDelegate()?.didReceiveMessageStatus(roomId: roomId, commentId: commentId, commentUniqueId: uniqueId, Status: status, userEmail: user)
            }
            return true
        default:
            return false
        }
    }
}
