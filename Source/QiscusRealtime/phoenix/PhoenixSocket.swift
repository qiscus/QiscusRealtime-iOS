//
//  PhoenixSocket.swift
//  QiscusRealtime
//
//  Phoenix Channels (serializer v2.0.0) socket: connection, heartbeat, reconnect with backoff,
//  user:me and room:<id> channels. All state is confined to `queue`.
//
//  Gateway contract (qismo-realtime): lib/qismo_realtime/topics.ex, lib/qismo_realtime_web/
//  user_socket.ex, user_channel.ex, room_channel.ex. Logs never carry a token, a URL with a token,
//  an email or a payload.
//

import Foundation

final class PhoenixSocket: PhoenixTransportDelegate {

    struct Config {
        var heartbeatInterval: TimeInterval = 30
        var joinTimeout: TimeInterval = 10
        /// Safety net: a token provider that never calls back counts as a failed attempt.
        var tokenTimeout: TimeInterval = 15
        /// Safety net: a websocket that reports neither open nor failure counts as a failed attempt.
        var connectTimeout: TimeInterval = 20
        /// The reconnect backoff starts over only after user:me stayed joined this long, so a
        /// "join ok then immediate close" loop does not reconnect (token fetch + /sync) every second.
        var stableConnectionAfter: TimeInterval = 30
        var maxRooms = 200
        var maxFailuresBeforeFirstJoin = 3
        /// Consecutive room token provider errors before a room is given up until the next reconnect or joinRoom.
        var maxRoomTokenFailures = 3
        /// Consecutive room rejoins (join timeout, channel error) without a successful join before the room is
        /// given up until the next reconnect or joinRoom.
        var maxRoomRejoinAttempts = 6
        /// An explicit joinRoom retries a refused / given up room at most this often, so an app that
        /// re-subscribes its whole room list often does not cost a room token + join per call.
        var refusedRoomRetryInterval: TimeInterval = 30
        /// transport_changed carries no jitter (sdk-api api/sdk/v2/realtime.go:449-454): the client spreads the
        /// config reload over random 0...this.
        var transportChangedJitterMs: Double = 5000
        /// Upper bound for the jitter_ms of a resync (gateway default 10 000 ms, feed.ex:150-159).
        var maxResyncJitterMs: Double = 60_000
        /// A stop refused by the gateway (`rate_limited`, room_channel.ex:74-76) is sent again at most this often.
        var maxTypingStopRetries = 3
        var typingBurst = 3
        /// A little under the gateway limit (1/s, burst 3, room_channel.ex): network jitter must not get a
        /// typing stop refused as rate_limited.
        var typingRefillPerSecond: Double = 1 / 1.1
        var backoff = PhoenixBackoff()
    }

    private enum PendingReply {
        case userJoin
        case roomJoin(roomId: String, seq: Int)
    }

    private final class RoomChannel {
        /// idle: waiting for user:me or for a rejoin backoff. refused: join refused or given up; retried on
        /// the next reconnect or an explicit joinRoom. closed: forgotten (the object is no longer in `rooms`).
        enum State { case idle, fetchingToken, joining, joined, refused, closed }

        let roomId: String
        var state: State = .idle
        var joinRef: String?
        /// Identifies the current join attempt; stale token callbacks and timers compare against it.
        var seq = 0
        var rejoinAttempt = 0
        var tokenFailures = 0
        var timer: PhoenixCancellable?      // token timeout, join timeout or rejoin backoff
        var bucket: PhoenixTokenBucket
        var pendingStop = false
        var drainTimer: PhoenixCancellable?
        /// ref of the last typing stop sent, to resend it when the gateway refuses it.
        var lastStopRef: String?
        var stopRetries = 0
        /// scheduler time of the last refusal / give up (nil while not refused)
        var refusedAt: TimeInterval?

        init(roomId: String, bucket: PhoenixTokenBucket) {
            self.roomId = roomId
            self.bucket = bucket
        }

        var topic: String { return PhoenixTopic.room(roomId) }
    }

    // MARK: Dependencies

    let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()
    private let baseURL: URL
    private let socketTokenProvider: QiscusPhoenixSocketTokenProvider
    private let roomTokenProvider: QiscusPhoenixRoomTokenProvider
    private let transportFactory: PhoenixTransportFactory
    private let scheduler: PhoenixScheduler
    private let random: (ClosedRange<Double>) -> Double
    private let mapper: PhoenixEventMapper
    private let config: Config

    // MARK: State (queue only)

    private var wantConnected = false
    private var fallbackAllowed = true
    private var attemptId = 0
    private var awaitingToken = false
    private var tokenTimer: PhoenixCancellable?
    private var transport: PhoenixTransport?
    /// Identifies the current transport; connection level timers compare against it.
    private var connectionId = 0
    private var connectTimer: PhoenixCancellable?
    private var transportOpen = false
    private var userJoined = false
    private var userJoinRef: String?
    private var userJoinTimer: PhoenixCancellable?
    private var stableTimer: PhoenixCancellable?
    private var refCounter = 0
    private var seqCounter = 0
    private var pending: [String: PendingReply] = [:]
    private var heartbeatTimer: PhoenixCancellable?
    private var pendingHeartbeatRef: String?
    private var reconnectTimer: PhoenixCancellable?
    private var reconnectAttempt = 0
    private var consecutiveFailures = 0
    private var hasJoinedEver = false
    private var resyncTimer: PhoenixCancellable?
    private var transportChangedTimer: PhoenixCancellable?
    private var reportedState: QiscusRealtimeConnectionState = .initial
    private var rooms: [String: RoomChannel] = [:]

    // MARK: Init

    init(socketURL: URL,
         userEmail: String,
         socketTokenProvider: @escaping QiscusPhoenixSocketTokenProvider,
         roomTokenProvider: @escaping QiscusPhoenixRoomTokenProvider,
         realtimeDelegate: @escaping () -> QiscusRealtimeDelegate?,
         phoenixDelegate: @escaping () -> QiscusPhoenixDelegate?,
         config: Config = Config(),
         queue: DispatchQueue = DispatchQueue(label: "com.qiscus.realtime.phoenix"),
         scheduler: PhoenixScheduler? = nil,
         transportFactory: PhoenixTransportFactory? = nil,
         random: @escaping (ClosedRange<Double>) -> Double = { Double.random(in: $0) },
         deliver: @escaping (@escaping () -> Void) -> Void = { block in DispatchQueue.main.async(execute: block) }) {
        self.baseURL = socketURL
        self.socketTokenProvider = socketTokenProvider
        self.roomTokenProvider = roomTokenProvider
        self.queue = queue
        self.config = config
        self.random = random
        self.scheduler = scheduler ?? PhoenixDispatchScheduler(queue: queue)
        let defaultFactory: PhoenixTransportFactory = { (url: URL) -> PhoenixTransport in
            return PhoenixURLSessionTransport(url: url)
        }
        self.transportFactory = transportFactory ?? defaultFactory
        self.mapper = PhoenixEventMapper(userEmail: userEmail,
                                         realtimeDelegate: realtimeDelegate,
                                         phoenixDelegate: phoenixDelegate,
                                         deliver: deliver)
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        tokenTimer?.cancel()
        connectTimer?.cancel()
        userJoinTimer?.cancel()
        stableTimer?.cancel()
        heartbeatTimer?.cancel()
        reconnectTimer?.cancel()
        resyncTimer?.cancel()
        transportChangedTimer?.cancel()
        for room in rooms.values {
            room.timer?.cancel()
            room.drainTimer?.cancel()
        }
        transport?.delegate = nil
        transport?.close()
    }

    // MARK: Public (thread safe)

    var isConnected: Bool {
        return syncOnQueue { transport != nil && transportOpen && userJoined }
    }

    /// When false the client never falls back and keeps reconnecting with backoff (an app on `phoenix`
    /// has no MQTT broker: sdk-api api/sdk/v2/realtime.go:141-147).
    var allowsFallback: Bool {
        get { return syncOnQueue { fallbackAllowed } }
        set { syncOnQueue { () -> Void in fallbackAllowed = newValue } }
    }

    func connect() {
        mapper.beginSessionIfNeeded()
        queue.async { [weak self] in self?.startSession() }
    }

    func disconnect() {
        mapper.endSession()
        queue.async { [weak self] in self?.stopSession(notify: true) }
    }

    func joinRoom(roomId: String) -> Bool {
        return syncOnQueue {
            guard !roomId.isEmpty else {
                QRLogger.errorPrint("phoenix joinRoom with empty room id")
                return false
            }
            if let existing = rooms[roomId] {
                // Explicit retry of a refused or given up room. A room waiting for its rejoin backoff keeps waiting.
                if userJoined, existing.state == .refused,
                   scheduler.now - (existing.refusedAt ?? -Double.infinity) >= config.refusedRoomRetryInterval {
                    existing.refusedAt = nil
                    existing.tokenFailures = 0
                    existing.rejoinAttempt = 0
                    startRoomJoin(existing)
                }
                return true
            }
            guard rooms.count < config.maxRooms else {
                QRLogger.errorPrint("phoenix joinRoom refused: \(config.maxRooms) rooms already wanted")
                return false
            }
            let room = RoomChannel(roomId: roomId,
                                   bucket: PhoenixTokenBucket(capacity: config.typingBurst, refillPerSecond: config.typingRefillPerSecond))
            rooms[roomId] = room
            if userJoined { startRoomJoin(room) }
            return true
        }
    }

    func leaveRoom(roomId: String) {
        queue.async { [weak self] in self?.removeRoom(roomId, sendLeave: true) }
    }

    func clearRooms() {
        queue.async { [weak self] in
            guard let self = self else { return }
            for id in Array(self.rooms.keys) { self.removeRoom(id, sendLeave: true) }
        }
    }

    func publishTyping(roomId: String, isTyping: Bool) -> Bool {
        return syncOnQueue {
            guard userJoined, let room = rooms[roomId], room.state == .joined, room.joinRef != nil else { return false }
            room.stopRetries = 0
            if room.bucket.tryTake(now: scheduler.now) {
                cancelPendingStop(room)
                sendTyping(room, isTyping: isTyping)
            } else if !isTyping {
                // Trailing stop: sent as soon as a token is available so typing never sticks.
                room.pendingStop = true
                scheduleDrain(room, minimumDelay: 0)
            } else {
                // A denied start is dropped; it supersedes a pending stop (user is typing again).
                cancelPendingStop(room)
            }
            return true
        }
    }

    // MARK: URL

    /// Appends token and vsn=2.0.0 to the socket URL, keeping the existing query.
    /// An empty path becomes /socket/websocket (sdk-api's default realtime_url is a bare
    /// wss://host); a path ending in /socket (the Phoenix JS endpoint style) gets /websocket.
    static func makeURL(base: URL, token: String) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/socket/websocket"
        } else {
            var path = components.path
            while path.hasSuffix("/") { path.removeLast() }
            if path.hasSuffix("/socket") {
                path += "/websocket"
            }
            components.path = path
        }
        var items = components.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == "token" || $0.name == "vsn" }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
        items.append(URLQueryItem(name: "token", value: encodedToken))
        items.append(URLQueryItem(name: "vsn", value: "2.0.0"))
        components.percentEncodedQueryItems = items
        return components.url
    }

    /// Error text safe for logs and the fallback reason: domain and code only (a localized description
    /// can carry a URL, and the socket URL carries the token).
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    /// The error handed to `disconnect(withError:)`: same domain, code and description, without userInfo
    /// (a URLError carries the failing URL, which holds the socket token, in its userInfo).
    static func sanitized(_ error: Error?) -> Error? {
        guard let error = error else { return nil }
        let nsError = error as NSError
        return NSError(domain: nsError.domain, code: nsError.code,
                       userInfo: [NSLocalizedDescriptionKey: nsError.localizedDescription])
    }

    // MARK: Session lifecycle (queue)

    private func syncOnQueue<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return block() }
        return queue.sync(execute: block)
    }

    private func startSession() {
        if wantConnected { return }   // idempotent
        wantConnected = true
        // owner callbacks (joined, resync, transport changed, fallback) of an earlier session are dropped.
        // Usually already done by connect(); needed here when a fallback happened after connect() saw an active session.
        mapper.beginSessionIfNeeded()
        consecutiveFailures = 0
        // a new session has its own fallback accounting (same as Android): a join in an earlier
        // session must not stop "both" from falling back when the gateway is down this time
        hasJoinedEver = false
        reconnectAttempt = 0
        beginAttempt()
    }

    private func stopSession(notify: Bool) {
        let wasActive = wantConnected
        wantConnected = false
        mapper.endSession()   // also drops what this session queued after disconnect() was called
        reconnectTimer?.cancel()
        reconnectTimer = nil
        transportChangedTimer?.cancel()
        transportChangedTimer = nil
        teardownConnection()
        guard wasActive, notify else { return }
        report(.disconnected)
        mapper.notifyDisconnect(nil)
    }

    private func beginAttempt() {
        guard wantConnected, transport == nil, !awaitingToken else { return }
        reconnectTimer?.cancel()
        reconnectTimer = nil
        report(.connecting)
        attemptId += 1
        let id = attemptId
        awaitingToken = true
        tokenTimer = scheduler.schedule(after: config.tokenTimeout) { [weak self] in
            self?.tokenTimedOut(id: id)
        }
        QRLogger.debugPrint("phoenix connecting to \(baseURL.host ?? "")")
        let queue = self.queue
        // A fresh one-time token for every attempt (user_socket.ex:93-103).
        socketTokenProvider { [weak self] result in
            queue.async { self?.tokenResult(id: id, result: result) }
        }
    }

    private func tokenTimedOut(id: Int) {
        guard id == attemptId, awaitingToken else { return }
        awaitingToken = false
        attemptId += 1
        tokenTimer = nil
        connectionFailed(reason: "socket token timeout", error: nil)
    }

    private func tokenResult(id: Int, result: Result<String, Error>) {
        // late completions (after a timeout, a disconnect or for an older attempt) are ignored
        guard id == attemptId, awaitingToken, wantConnected else { return }
        awaitingToken = false
        tokenTimer?.cancel()
        tokenTimer = nil
        switch result {
        case .failure(let error):
            connectionFailed(reason: "socket token error: \(PhoenixSocket.describe(error))", error: error)
        case .success(let token):
            guard !token.isEmpty, let url = PhoenixSocket.makeURL(base: baseURL, token: token) else {
                connectionFailed(reason: "invalid socket token or url", error: nil)
                return
            }
            let newTransport: PhoenixTransport
            do {
                newTransport = try transportFactory(url)
            } catch {
                connectionFailed(reason: "transport not created: \(PhoenixSocket.describe(error))", error: error)
                return
            }
            connectionId += 1
            let cid = connectionId
            newTransport.delegate = self
            transport = newTransport
            transportOpen = false
            connectTimer = scheduler.schedule(after: config.connectTimeout) { [weak self] in
                guard let self = self, cid == self.connectionId, !self.transportOpen else { return }
                self.connectTimer = nil
                self.connectionFailed(reason: "connect timeout", error: nil)
            }
            newTransport.open()
        }
    }

    /// Closes the connection and resets per connection state. Wanted rooms are kept.
    private func teardownConnection() {
        attemptId += 1
        connectionId += 1
        awaitingToken = false
        tokenTimer?.cancel()
        tokenTimer = nil
        connectTimer?.cancel()
        connectTimer = nil
        let current = transport
        transport = nil
        transportOpen = false
        current?.delegate = nil
        current?.close()
        userJoined = false
        userJoinRef = nil
        userJoinTimer?.cancel()
        userJoinTimer = nil
        stableTimer?.cancel()
        stableTimer = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        pendingHeartbeatRef = nil
        pending.removeAll()
        resyncTimer?.cancel()
        resyncTimer = nil
        for room in rooms.values { resetRoom(room) }
    }

    private func resetRoom(_ room: RoomChannel) {
        room.timer?.cancel()
        room.timer = nil
        cancelPendingStop(room)
        room.lastStopRef = nil
        room.joinRef = nil
        room.state = .idle
        room.rejoinAttempt = 0
        room.tokenFailures = 0
        room.seq = nextSeq()
    }

    /// Socket failed or closed (or never opened). Counts failures before the first join, reconnects with backoff.
    private func connectionFailed(reason: String, error: Error?) {
        let wasJoined = userJoined
        teardownConnection()
        guard wantConnected else { return }
        QRLogger.errorPrint("phoenix connection failed: \(reason)")
        if !hasJoinedEver {
            consecutiveFailures += 1
            if fallbackAllowed, consecutiveFailures >= config.maxFailuresBeforeFirstJoin {
                stopForFallback(reason: reason)
                return
            }
        }
        if wasJoined { report(.disconnected) }
        mapper.notifyDisconnect(PhoenixSocket.sanitized(error))
        let delay = config.backoff.delay(attempt: reconnectAttempt, random: random)
        reconnectAttempt += 1
        reconnectTimer = scheduler.schedule(after: delay) { [weak self] in
            self?.reconnectTimer = nil
            self?.beginAttempt()
        }
    }

    private func stopForFallback(reason: String) {
        wantConnected = false
        reconnectTimer?.cancel()
        reconnectTimer = nil
        transportChangedTimer?.cancel()
        transportChangedTimer = nil
        report(.disconnected)
        // dropped if the owner already started a new session or disconnected before it is delivered
        mapper.markSessionStopped()
        mapper.notifyFallback(reason: reason)
    }

    private func report(_ state: QiscusRealtimeConnectionState) {
        guard state != reportedState else { return }
        reportedState = state
        mapper.notifyConnectionState(state)
    }

    // MARK: Transport callbacks

    func transportDidOpen(_ transport: PhoenixTransport) {
        queue.async { [weak self] in self?.handleOpen(transport) }
    }

    func transport(_ transport: PhoenixTransport, didReceiveText text: String) {
        queue.async { [weak self] in self?.handleText(transport, text) }
    }

    func transport(_ transport: PhoenixTransport, didCloseWithError error: Error?) {
        queue.async { [weak self] in
            guard let self = self, transport === self.transport else { return }
            let reason = error.map { "socket closed: \(PhoenixSocket.describe($0))" } ?? "socket closed"
            self.connectionFailed(reason: reason, error: error)
        }
    }

    private func handleOpen(_ opened: PhoenixTransport) {
        guard opened === transport, !transportOpen else { return }
        transportOpen = true
        connectTimer?.cancel()
        connectTimer = nil
        sendUserJoin()
        scheduleHeartbeat()
    }

    private func handleText(_ source: PhoenixTransport, _ text: String) {
        guard source === transport else { return }
        let frame: PhoenixFrame
        do {
            frame = try PhoenixFrame.decode(text)
        } catch {
            QRLogger.errorPrint("phoenix dropped malformed frame: \(error)")
            return
        }
        if frame.event == PhoenixEvent.reply {
            handleReply(frame)
            return
        }
        if frame.topic == PhoenixTopic.userMe {
            handleUserEvent(frame)
        } else if frame.topic.hasPrefix(PhoenixTopic.roomPrefix) {
            handleRoomEvent(frame)
        }
    }

    // MARK: Sending

    private func nextRef() -> String {
        refCounter += 1
        return String(refCounter)
    }

    private func nextSeq() -> Int {
        seqCounter += 1
        return seqCounter
    }

    @discardableResult
    private func send(_ frame: PhoenixFrame) -> Bool {
        guard let current = transport, transportOpen else { return false }
        let text: String
        do {
            text = try frame.encode()
        } catch {
            QRLogger.errorPrint("phoenix failed to encode \(frame.event) for \(frame.topic)")
            return false
        }
        QRLogger.debugPrint("phoenix send \(frame.event) \(frame.topic)")
        current.send(text) { [weak self, weak current] error in
            guard let error = error else { return }
            self?.queue.async {
                guard let self = self, let current = current, current === self.transport else { return }
                self.connectionFailed(reason: "send failed: \(PhoenixSocket.describe(error))", error: error)
            }
        }
        return true
    }

    // MARK: Heartbeat

    private func scheduleHeartbeat() {
        let cid = connectionId
        heartbeatTimer = scheduler.schedule(after: config.heartbeatInterval) { [weak self] in
            guard let self = self, cid == self.connectionId else { return }
            self.heartbeatTick()
        }
    }

    private func heartbeatTick() {
        heartbeatTimer = nil
        guard transport != nil, transportOpen else { return }
        if pendingHeartbeatRef != nil {
            connectionFailed(reason: "heartbeat timeout", error: nil)
            return
        }
        let ref = nextRef()
        pendingHeartbeatRef = ref
        send(PhoenixFrame(joinRef: nil, ref: ref, topic: PhoenixTopic.heartbeat, event: PhoenixEvent.heartbeat, payload: [String: Any]()))
        scheduleHeartbeat()
    }

    // MARK: user:me

    private func sendUserJoin() {
        let ref = nextRef()
        userJoinRef = ref
        pending[ref] = .userJoin
        send(PhoenixFrame(joinRef: ref, ref: ref, topic: PhoenixTopic.userMe, event: PhoenixEvent.join, payload: [String: Any]()))
        let cid = connectionId
        userJoinTimer = scheduler.schedule(after: config.joinTimeout) { [weak self] in
            guard let self = self, cid == self.connectionId, self.userJoinRef == ref, !self.userJoined else { return }
            self.connectionFailed(reason: "user:me join timeout", error: nil)
        }
    }

    private func handleUserJoinReply(ok: Bool, response: [String: Any]) {
        userJoinTimer?.cancel()
        userJoinTimer = nil
        guard ok else {
            let reason = PhoenixPayload.string(response["reason"]) ?? "error"
            connectionFailed(reason: "user:me join refused: \(reason)", error: nil)
            return
        }
        userJoined = true
        hasJoinedEver = true
        consecutiveFailures = 0
        // reconnectAttempt is NOT reset here: only once the connection stayed up (see Config.stableConnectionAfter)
        let cid = connectionId
        stableTimer?.cancel()
        stableTimer = scheduler.schedule(after: config.stableConnectionAfter) { [weak self] in
            guard let self = self, cid == self.connectionId, self.userJoined else { return }
            self.stableTimer = nil
            self.reconnectAttempt = 0
        }
        report(.connected)
        // the gateway does not replay what was published while away (user_channel.ex): the owner syncs
        mapper.notifyUserChannelJoined()
        for id in rooms.keys.sorted() {
            if let room = rooms[id] { startRoomJoin(room) }
        }
    }

    private func handleUserEvent(_ frame: PhoenixFrame) {
        if let joinRef = frame.joinRef, joinRef != userJoinRef { return }   // stale channel instance
        let payload = frame.payloadObject
        switch frame.event {
        case PhoenixEvent.error, PhoenixEvent.close:
            connectionFailed(reason: "user:me \(frame.event)", error: nil)
        case PhoenixEvent.resync:
            // {"payload": "<JSON string {\"reason\",\"jitter_ms\"}>", "ts"} (feed.ex:150-159, sdk-api
            // pubsub/routing.go:595-600); jitter_ms may be absent: sync right away.
            let inner = PhoenixPayload.object(payload["payload"])
            let jitter = PhoenixPayload.double(inner["jitter_ms"]) ?? 0
            scheduleResync(jitterMs: min(jitter, config.maxResyncJitterMs))
        case PhoenixEvent.transportChanged:
            // {"payload": "<JSON string {\"transport\",\"previous\",\"realtime_url\"}>", "ts"}
            // (sdk-api api/sdk/v2/realtime.go:449-454): no jitter on the wire, the client waits its own.
            let inner = PhoenixPayload.object(payload["payload"])
            scheduleTransportChanged(transport: PhoenixPayload.string(inner["transport"]))
        default:
            if !mapper.handleUserEvent(frame.event, payload: payload) {
                QRLogger.debugPrint("phoenix ignored user:me event \(frame.event)")
            }
        }
    }

    private func jitterDelay(_ jitterMs: Double) -> TimeInterval {
        let bound = jitterMs.isFinite ? max(0, jitterMs) : 0
        return random(0...bound) / 1000
    }

    private func scheduleResync(jitterMs: Double) {
        guard resyncTimer == nil else { return }   // coalesce
        resyncTimer = scheduler.schedule(after: jitterDelay(jitterMs)) { [weak self] in
            guard let self = self else { return }
            self.resyncTimer = nil
            self.mapper.notifyResyncRequested()
        }
    }

    private func scheduleTransportChanged(transport: String?) {
        transportChangedTimer?.cancel()
        transportChangedTimer = scheduler.schedule(after: jitterDelay(config.transportChangedJitterMs)) { [weak self] in
            guard let self = self else { return }
            self.transportChangedTimer = nil
            self.mapper.notifyTransportChanged(transport)
        }
    }

    // MARK: Replies

    private func handleReply(_ frame: PhoenixFrame) {
        guard let ref = frame.ref else { return }
        if ref == pendingHeartbeatRef {
            pendingHeartbeatRef = nil
            return
        }
        let payload = frame.payloadObject
        let ok = (payload["status"] as? String) == "ok"
        let response = payload["response"] as? [String: Any] ?? [:]
        guard let reply = pending.removeValue(forKey: ref) else {
            // typing is answered only when refused (room_channel.ex:74-76); leave replies are ignored
            if !ok, frame.topic.hasPrefix(PhoenixTopic.roomPrefix) {
                handleRoomPushRefused(roomId: String(frame.topic.dropFirst(PhoenixTopic.roomPrefix.count)), ref: ref)
            }
            return
        }
        switch reply {
        case .userJoin:
            handleUserJoinReply(ok: ok, response: response)
        case .roomJoin(let roomId, let seq):
            handleRoomJoinReply(roomId: roomId, seq: seq, ok: ok, response: response)
        }
    }

    // MARK: Rooms

    private func dropPendingJoin(_ room: RoomChannel) {
        if let ref = room.joinRef { pending.removeValue(forKey: ref) }
    }

    /// Requires userJoined. Fetches a room token and joins room:<id>.
    private func startRoomJoin(_ room: RoomChannel) {
        guard userJoined, transport != nil else { return }
        room.timer?.cancel()
        room.timer = nil
        cancelPendingStop(room)
        room.lastStopRef = nil
        dropPendingJoin(room)
        room.joinRef = nil
        room.state = .fetchingToken
        let seq = nextSeq()
        room.seq = seq
        let roomId = room.roomId
        room.timer = scheduler.schedule(after: config.tokenTimeout) { [weak self] in
            self?.roomTokenFailed(roomId: roomId, seq: seq, reason: "room token timeout")
        }
        let queue = self.queue
        roomTokenProvider(roomId) { [weak self] result in
            queue.async { self?.roomTokenResult(roomId: roomId, seq: seq, result: result) }
        }
    }

    private func roomTokenResult(roomId: String, seq: Int, result: Result<String, Error>) {
        // late completions (older attempt, old socket, left room) are ignored through seq
        guard userJoined, let room = rooms[roomId], room.seq == seq, room.state == .fetchingToken else { return }
        room.timer?.cancel()
        room.timer = nil
        switch result {
        case .failure(let error):
            roomTokenFailed(roomId: roomId, seq: seq, reason: "room token error: \(PhoenixSocket.describe(error))")
        case .success(let token):
            room.tokenFailures = 0
            let ref = nextRef()
            room.joinRef = ref
            room.state = .joining
            pending[ref] = .roomJoin(roomId: roomId, seq: seq)
            send(PhoenixFrame(joinRef: ref, ref: ref, topic: room.topic, event: PhoenixEvent.join, payload: ["token": token]))
            room.timer = scheduler.schedule(after: config.joinTimeout) { [weak self] in
                self?.roomJoinTimedOut(roomId: roomId, seq: seq)
            }
        }
    }

    private func roomTokenFailed(roomId: String, seq: Int, reason: String) {
        guard userJoined, let room = rooms[roomId], room.seq == seq, room.state == .fetchingToken else { return }
        room.timer?.cancel()
        room.timer = nil
        room.tokenFailures += 1
        QRLogger.errorPrint("phoenix room \(roomId) \(reason)")
        if room.tokenFailures >= config.maxRoomTokenFailures {
            giveUpRoom(room, reason: "\(room.tokenFailures) token failures")
        } else {
            scheduleRoomRejoin(room)
        }
    }

    private func roomJoinTimedOut(roomId: String, seq: Int) {
        guard userJoined, let room = rooms[roomId], room.seq == seq, room.state == .joining else { return }
        QRLogger.errorPrint("phoenix room \(roomId) join timeout")
        if let ref = room.joinRef {
            pending.removeValue(forKey: ref)
            send(PhoenixFrame(joinRef: ref, ref: nextRef(), topic: room.topic, event: PhoenixEvent.leave, payload: [String: Any]()))
        }
        scheduleRoomRejoin(room)
    }

    private func handleRoomJoinReply(roomId: String, seq: Int, ok: Bool, response: [String: Any]) {
        guard let room = rooms[roomId], room.seq == seq, room.state == .joining else { return }
        room.timer?.cancel()
        room.timer = nil
        if ok {
            room.state = .joined
            room.rejoinAttempt = 0
            room.tokenFailures = 0
            QRLogger.debugPrint("phoenix joined room \(roomId)")
        } else {
            // Refused (`unauthorized`, also over the 200 rooms cap, room_channel.ex:54): do not loop.
            // Retried on the next reconnect or an explicit joinRoom.
            room.state = .refused
            room.refusedAt = scheduler.now
            room.joinRef = nil
            let reason = PhoenixPayload.string(response["reason"]) ?? "error"
            QRLogger.errorPrint("phoenix room \(roomId) join refused: \(reason)")
        }
    }

    private func giveUpRoom(_ room: RoomChannel, reason: String) {
        room.timer?.cancel()
        room.timer = nil
        cancelPendingStop(room)
        dropPendingJoin(room)
        room.joinRef = nil
        room.state = .refused
        room.refusedAt = scheduler.now
        room.seq = nextSeq()
        QRLogger.errorPrint("phoenix room \(room.roomId) given up after \(reason)")
    }

    /// Rejoin after backoff with a NEW room token. Bounded by Config.maxRoomRejoinAttempts.
    private func scheduleRoomRejoin(_ room: RoomChannel) {
        if room.rejoinAttempt >= config.maxRoomRejoinAttempts {
            giveUpRoom(room, reason: "\(room.rejoinAttempt) rejoin attempts")
            return
        }
        room.timer?.cancel()
        cancelPendingStop(room)
        room.lastStopRef = nil
        dropPendingJoin(room)
        room.joinRef = nil
        room.state = .idle
        let seq = nextSeq()
        room.seq = seq
        let delay = config.backoff.delay(attempt: room.rejoinAttempt, random: random)
        room.rejoinAttempt += 1
        let roomId = room.roomId
        room.timer = scheduler.schedule(after: delay) { [weak self] in
            guard let self = self, self.userJoined, let room = self.rooms[roomId],
                  room.seq == seq, room.state == .idle else { return }
            room.timer = nil
            self.startRoomJoin(room)
        }
    }

    private func handleRoomEvent(_ frame: PhoenixFrame) {
        let roomId = String(frame.topic.dropFirst(PhoenixTopic.roomPrefix.count))
        guard let room = rooms[roomId] else { return }   // left or unknown room
        if let joinRef = frame.joinRef, joinRef != room.joinRef { return }   // stale channel instance
        switch frame.event {
        case PhoenixEvent.error:
            QRLogger.errorPrint("phoenix room \(roomId) channel error, rejoining")
            scheduleRoomRejoin(room)
        case PhoenixEvent.close, PhoenixEvent.roomLeft:
            // room_left: the user was removed and the server stops the channel (room_channel.ex:84-88).
            // A server phx_close is treated the same: forget the room until an explicit joinRoom.
            QRLogger.debugPrint("phoenix room \(roomId) \(frame.event), forgotten")
            removeRoom(roomId, sendLeave: false)
        default:
            if !mapper.handleRoomEvent(frame.event, topicRoomId: roomId, payload: frame.payloadObject) {
                QRLogger.debugPrint("phoenix ignored room event \(frame.event)")
            }
        }
    }

    private func removeRoom(_ roomId: String, sendLeave: Bool) {
        guard let room = rooms.removeValue(forKey: roomId) else { return }
        room.timer?.cancel()
        room.timer = nil
        cancelPendingStop(room)   // a throttled stop of a left room is never sent
        room.lastStopRef = nil
        room.seq = nextSeq()
        if let ref = room.joinRef {
            pending.removeValue(forKey: ref)
            if sendLeave, userJoined, room.state == .joining || room.state == .joined {
                send(PhoenixFrame(joinRef: ref, ref: nextRef(), topic: room.topic, event: PhoenixEvent.leave, payload: [String: Any]()))
            }
        }
        room.joinRef = nil
        room.state = .closed
    }

    // MARK: Typing

    private func cancelPendingStop(_ room: RoomChannel) {
        room.pendingStop = false
        room.drainTimer?.cancel()
        room.drainTimer = nil
    }

    private func sendTyping(_ room: RoomChannel, isTyping: Bool) {
        guard let joinRef = room.joinRef else { return }
        let ref = nextRef()
        room.lastStopRef = isTyping ? nil : ref
        send(PhoenixFrame(joinRef: joinRef, ref: ref, topic: room.topic, event: PhoenixEvent.typing, payload: ["status": isTyping ? 1 : 0]))
    }

    /// The gateway refused a push on room:<id> (typing over its limit: `rate_limited`). A refused stop is
    /// sent again (bounded) so typing does not stick on the other side; a refused start is dropped.
    private func handleRoomPushRefused(roomId: String, ref: String) {
        guard let room = rooms[roomId], room.state == .joined, room.lastStopRef == ref else { return }
        room.lastStopRef = nil
        guard room.stopRetries < config.maxTypingStopRetries else {
            QRLogger.errorPrint("phoenix room \(roomId) typing stop refused, retries exhausted")
            return
        }
        room.stopRetries += 1
        room.pendingStop = true
        let refill = config.typingRefillPerSecond > 0 ? 1 / config.typingRefillPerSecond : 1
        scheduleDrain(room, minimumDelay: refill)
    }

    private func scheduleDrain(_ room: RoomChannel, minimumDelay: TimeInterval) {
        guard room.drainTimer == nil else { return }
        let wait = max(0.001, minimumDelay, room.bucket.timeUntilNextToken(now: scheduler.now))
        let roomId = room.roomId
        let seq = room.seq
        room.drainTimer = scheduler.schedule(after: wait) { [weak self] in
            guard let self = self, let room = self.rooms[roomId], room.seq == seq else { return }
            room.drainTimer = nil
            guard room.pendingStop, room.state == .joined else { return }
            if room.bucket.tryTake(now: self.scheduler.now) {
                room.pendingStop = false
                self.sendTyping(room, isTyping: false)
            } else {
                self.scheduleDrain(room, minimumDelay: 0)
            }
        }
    }
}
