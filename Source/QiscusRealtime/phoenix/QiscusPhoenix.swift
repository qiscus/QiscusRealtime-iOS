//
//  QiscusPhoenix.swift
//  QiscusRealtime
//
//  Public API of the Phoenix Channels realtime transport (qismo-realtime gateway).
//  Events are delivered through the existing QiscusRealtimeDelegate and connectionState.
//

import Foundation

/// Provides a fresh, one-time socket token. Called for every connect and reconnect attempt, on the
/// client's internal queue: do the work asynchronously and call `completion` exactly once.
public typealias QiscusPhoenixSocketTokenProvider = (_ completion: @escaping (Result<String, Error>) -> Void) -> Void

/// Provides a room token for room:<roomId>. Called for every join and rejoin of that room.
public typealias QiscusPhoenixRoomTokenProvider = (_ roomId: String, _ completion: @escaping (Result<String, Error>) -> Void) -> Void

public protocol QiscusPhoenixDelegate: AnyObject {
    /// user:me joined (initial or re-join): the owner must run a sync now.
    func phoenixUserChannelJoined()
    /// gateway pushed `resync`; the client already waited random 0...jitter_ms (read from the inner payload
    /// JSON string, no wait when absent): the owner must run a sync now.
    func phoenixResyncRequested()
    /// gateway pushed `transport_changed`; the client already waited its own random 0...5000 ms (the event carries
    /// no jitter): owner must reload the app config and re-select transport. `transport` = the "transport" value
    /// of the inner payload JSON string, if present (a hint only; the config is the source of truth).
    func phoenixTransportChanged(transport: String?)
    /// 3 consecutive failures before the first successful join and `allowsFallback` is true: owner must fall back
    /// to MQTT. Called once; client stops. Never called once user:me joined, nor when `allowsFallback` is false.
    func phoenixDidFallback(reason: String)
}

/// Holds the delegates. QiscusRealtimeDelegate is not class bound, so class delegates are kept weakly
/// (like a `weak var`) and value type delegates strongly.
final class PhoenixDelegateStore {
    private let lock = NSLock()
    private weak var weakRealtime: AnyObject?
    private var strongRealtime: QiscusRealtimeDelegate?
    private weak var weakPhoenix: QiscusPhoenixDelegate?

    var realtime: QiscusRealtimeDelegate? {
        get {
            lock.lock(); defer { lock.unlock() }
            if let object = weakRealtime as? QiscusRealtimeDelegate { return object }
            return strongRealtime
        }
        set {
            lock.lock(); defer { lock.unlock() }
            weakRealtime = nil
            strongRealtime = nil
            guard let value = newValue else { return }
            if type(of: value) is AnyClass {
                weakRealtime = value as AnyObject
            } else {
                strongRealtime = value
            }
        }
    }

    var phoenix: QiscusPhoenixDelegate? {
        get {
            lock.lock(); defer { lock.unlock() }
            return weakPhoenix
        }
        set {
            lock.lock(); defer { lock.unlock() }
            weakPhoenix = newValue
        }
    }
}

public class QiscusPhoenix {
    private let socket: PhoenixSocket
    private let store: PhoenixDelegateStore

    /// Existing realtime delegate. Held weakly when it is a class instance.
    public var delegate: QiscusRealtimeDelegate? {
        get { return store.realtime }
        set { store.realtime = newValue }
    }

    /// Held weakly.
    public var phoenixDelegate: QiscusPhoenixDelegate? {
        get { return store.phoenix }
        set { store.phoenix = newValue }
    }

    /// Socket open AND user:me joined.
    public var isConnected: Bool {
        return socket.isConnected
    }

    /// Default true. Set false when there is nothing to fall back to (an app on `phoenix` has no MQTT broker):
    /// the client then never calls `phoenixDidFallback` and keeps reconnecting with backoff (capped at 60 s).
    public var allowsFallback: Bool {
        get { return socket.allowsFallback }
        set { socket.allowsFallback = newValue }
    }

    /// - Parameters:
    ///   - socketURL: gateway socket URL (wss://host/socket/websocket or just wss://host). `token` and `vsn=2.0.0` are appended.
    ///   - userEmail: current user's email; typing, read and delivered events from this user are ignored.
    ///   - socketTokenProvider: returns a fresh one-time socket token for every connect attempt.
    ///   - roomTokenProvider: returns a room token for every room join.
    public init(socketURL: URL,
                userEmail: String,
                socketTokenProvider: @escaping QiscusPhoenixSocketTokenProvider,
                roomTokenProvider: @escaping QiscusPhoenixRoomTokenProvider) {
        let store = PhoenixDelegateStore()
        self.store = store
        self.socket = PhoenixSocket(socketURL: socketURL,
                                    userEmail: userEmail,
                                    socketTokenProvider: socketTokenProvider,
                                    roomTokenProvider: roomTokenProvider,
                                    realtimeDelegate: { store.realtime },
                                    phoenixDelegate: { store.phoenix })
    }

    /// Idempotent.
    public func connect() {
        socket.connect()
    }

    /// Closes the socket and stops reconnecting. Wanted rooms are kept.
    public func disconnect() {
        socket.disconnect()
    }

    /// Returns false when 200 rooms are already wanted (or the id is empty). A room refused by the gateway or
    /// given up is retried by calling this again; a room the gateway closed (`room_left`) is forgotten until then.
    public func joinRoom(roomId: String) -> Bool {
        return socket.joinRoom(roomId: roomId)
    }

    public func leaveRoom(roomId: String) {
        socket.leaveRoom(roomId: roomId)
    }

    /// Forget all wanted rooms (logout).
    public func clearRooms() {
        socket.clearRooms()
    }

    /// Returns false if the room channel is not joined. Throttled to stay under the gateway limit.
    public func publishTyping(roomId: String, isTyping: Bool) -> Bool {
        return socket.publishTyping(roomId: roomId, isTyping: isTyping)
    }
}
