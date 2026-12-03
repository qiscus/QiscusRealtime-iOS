//
//  PhoenixTestSupport.swift
//  QiscusRealtimeTests
//
//  Fakes for the Phoenix socket: transport, scheduler/clock, delegate recorder and a harness.
//  Nothing here touches the network.
//

import XCTest
@testable import QiscusRealtime

final class FakePhoenixTransport: PhoenixTransport {
    weak var delegate: PhoenixTransportDelegate?
    let url: URL
    private(set) var sent: [String] = []
    private(set) var closeCount = 0
    private(set) var openCalled = false
    var sendError: Error?

    init(url: URL) {
        self.url = url
    }

    func open() {
        openCalled = true
    }

    func send(_ text: String, completion: @escaping (Error?) -> Void) {
        sent.append(text)
        completion(sendError)
    }

    func close() {
        closeCount += 1
    }

    var frames: [PhoenixFrame] {
        return sent.compactMap { try? PhoenixFrame.decode($0) }
    }

    func frames(event: String, topic: String? = nil) -> [PhoenixFrame] {
        return frames.filter { $0.event == event && (topic == nil || $0.topic == topic) }
    }

    func simulateOpen() {
        delegate?.transportDidOpen(self)
    }

    func simulateText(_ text: String) {
        delegate?.transport(self, didReceiveText: text)
    }

    func simulateClose(error: Error? = nil) {
        delegate?.transport(self, didCloseWithError: error)
    }
}

final class FakePhoenixTimer: PhoenixCancellable {
    var cancelled = false

    func cancel() {
        cancelled = true
    }
}

final class FakePhoenixScheduler: PhoenixScheduler {
    private struct Entry {
        let fireAt: TimeInterval
        let order: Int
        let timer: FakePhoenixTimer
        let block: () -> Void
    }

    private(set) var now: TimeInterval = 0
    private var entries: [Entry] = []
    private var counter = 0

    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> PhoenixCancellable {
        counter += 1
        let timer = FakePhoenixTimer()
        entries.append(Entry(fireAt: now + max(0, delay), order: counter, timer: timer, block: block))
        return timer
    }

    /// Runs due timers in time order. Must be called on the socket queue.
    func advance(by seconds: TimeInterval) {
        let target = now + seconds
        while true {
            entries.removeAll { $0.timer.cancelled }
            let due = entries.filter { $0.fireAt <= target }
            guard let next = due.min(by: { ($0.fireAt, $0.order) < ($1.fireAt, $1.order) }) else { break }
            entries.removeAll { $0.timer === next.timer }
            now = max(now, next.fireAt)
            next.block()
        }
        now = target
    }
}

final class PhoenixRecorder: QiscusRealtimeDelegate, QiscusPhoenixDelegate {
    var events: [String] = []
    var states: [QiscusRealtimeConnectionState] = []
    var disconnectCount = 0
    var joinedCount = 0
    var resyncCount = 0
    var transportChanges: [String?] = []
    var fallbackReasons: [String] = []

    // QiscusRealtimeDelegate
    func connectionState(change state: QiscusRealtimeConnectionState) {
        states.append(state)
    }

    var disconnectErrors: [Error?] = []

    func disconnect(withError err: Error?) {
        disconnectCount += 1
        disconnectErrors.append(err)
    }

    func didReceiveUser(userEmail: String, isOnline: Bool, timestamp: String) {
        events.append("online|\(userEmail)|\(isOnline)|\(timestamp)")
    }

    func didReceiveMessage(data: String) {
        events.append("message|\(data)")
    }

    func didReceiveUpdatedMessage(data: String) {
        events.append("updated|\(data)")
    }

    func didReceiveMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String) {
        events.append("status|\(roomId)|\(commentId)|\(commentUniqueId)|\(Status)|\(userEmail)")
    }

    func didReceiveUser(typing: Bool, roomId: String, userEmail: String) {
        events.append("typing|\(typing)|\(roomId)|\(userEmail)")
    }

    func didReceiveUserAI(roomId: String, data: String) {
        events.append("ai|\(roomId)|\(data)")
    }

    func didReceiveRoomEvent(roomID: String, data: String) {
        events.append("roomEvent|\(roomID)|\(data)")
    }

    func didReceiveRoomDelete(roomID: String, data: String) {
        events.append("roomDelete|\(roomID)|\(data)")
    }

    // QiscusPhoenixDelegate
    func phoenixUserChannelJoined() {
        joinedCount += 1
    }

    func phoenixResyncRequested() {
        resyncCount += 1
    }

    func phoenixTransportChanged(transport: String?) {
        transportChanges.append(transport)
    }

    func phoenixDidFallback(reason: String) {
        fallbackReasons.append(reason)
    }
}

struct PhoenixTestError: Error {}

/// Builds a PhoenixSocket wired to fakes. Providers answer synchronously (unless captured); the socket hops onto its queue.
final class PhoenixHarness {
    let scheduler = FakePhoenixScheduler()
    let recorder = PhoenixRecorder()
    let userEmail: String
    private(set) var transports: [FakePhoenixTransport] = []
    private(set) var socketTokenCalls = 0
    private(set) var roomTokenCalls: [String] = []
    /// Consumed in order; when empty the provider returns "socket-token-N".
    var socketTokenResults: [Result<String, Error>] = []
    /// Consumed in order; when empty the provider returns "room-token-N".
    var roomTokenResults: [Result<String, Error>] = []
    /// When true the socket token provider keeps its completions instead of answering.
    var captureSocketTokens = false
    private(set) var capturedSocketTokens: [(Result<String, Error>) -> Void] = []
    /// When true the room token provider keeps its completions instead of answering.
    var captureRoomTokens = false
    private(set) var capturedRoomTokens: [(Result<String, Error>) -> Void] = []
    /// When set, the transport factory throws it instead of creating a transport.
    var transportFactoryError: Error?
    /// When true, delegate calls are queued (like DispatchQueue.main.async) until runDeliveries().
    let deferDelivery: Bool
    private let deliveriesLock = NSLock()
    private var deliveries: [() -> Void] = []
    private(set) var socket: PhoenixSocket!

    init(userEmail: String = "me@example.com", deferDelivery: Bool = false, config: PhoenixSocket.Config = PhoenixSocket.Config()) {
        self.userEmail = userEmail
        self.deferDelivery = deferDelivery
        socket = PhoenixSocket(
            socketURL: URL(string: "wss://rt.example.com/socket/websocket")!,
            userEmail: userEmail,
            socketTokenProvider: { [unowned self] completion in
                self.socketTokenCalls += 1
                if self.captureSocketTokens {
                    self.capturedSocketTokens.append(completion)
                } else if self.socketTokenResults.isEmpty {
                    completion(.success("socket-token-\(self.socketTokenCalls)"))
                } else {
                    completion(self.socketTokenResults.removeFirst())
                }
            },
            roomTokenProvider: { [unowned self] roomId, completion in
                self.roomTokenCalls.append(roomId)
                if self.captureRoomTokens {
                    self.capturedRoomTokens.append(completion)
                } else if self.roomTokenResults.isEmpty {
                    completion(.success("room-token-\(self.roomTokenCalls.count)"))
                } else {
                    completion(self.roomTokenResults.removeFirst())
                }
            },
            realtimeDelegate: { [unowned self] in self.recorder },
            phoenixDelegate: { [unowned self] in self.recorder },
            config: config,
            queue: DispatchQueue(label: "com.qiscus.realtime.phoenix.test"),
            scheduler: scheduler,
            transportFactory: { [unowned self] url in
                if let error = self.transportFactoryError { throw error }
                let transport = FakePhoenixTransport(url: url)
                self.transports.append(transport)
                return transport
            },
            random: { $0.upperBound },
            deliver: { [unowned self] block in
                if self.deferDelivery {
                    self.deliveriesLock.lock()
                    self.deliveries.append(block)
                    self.deliveriesLock.unlock()
                } else {
                    block()
                }
            })
    }

    /// Runs the queued delegate calls (deferDelivery only), like the main queue would later.
    /// flushFirst false runs them without waiting for work still queued on the socket queue.
    func runDeliveries(flushFirst: Bool = true) {
        if flushFirst { flush() }
        deliveriesLock.lock()
        let blocks = deliveries
        deliveries.removeAll()
        deliveriesLock.unlock()
        blocks.forEach { $0() }
    }

    /// Blocks the socket queue until the returned closure is called.
    func blockSocketQueue() -> () -> Void {
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        socket.queue.async {
            entered.signal()
            gate.wait()
        }
        entered.wait()
        return { gate.signal() }
    }

    /// Answers a captured socket token completion from the test thread, like a late network callback.
    func answerSocketToken(_ index: Int, _ result: Result<String, Error>) {
        capturedSocketTokens[index](result)
        flush()
    }

    /// Answers a captured room token completion from the test thread.
    func answerRoomToken(_ index: Int, _ result: Result<String, Error>) {
        capturedRoomTokens[index](result)
        flush()
    }

    // MARK: Control

    /// Drains the socket queue, including work enqueued by earlier work.
    func flush() {
        for _ in 0..<6 { socket.queue.sync {} }
    }

    func advance(_ seconds: TimeInterval) {
        socket.queue.sync { scheduler.advance(by: seconds) }
        flush()
    }

    var transport: FakePhoenixTransport {
        return transports.last!
    }

    func connect() {
        socket.connect()
        flush()
    }

    /// connect + transport open
    @discardableResult
    func connectAndOpen() -> FakePhoenixTransport {
        connect()
        let t = transport
        t.simulateOpen()
        flush()
        return t
    }

    /// connect + transport open + user:me join ok
    @discardableResult
    func connectAndJoin() -> FakePhoenixTransport {
        let t = connectAndOpen()
        replyOk(t, to: userJoinFrame(t)!)
        return t
    }

    /// Opens and joins the latest transport (after a reconnect).
    @discardableResult
    func openAndJoinLatest() -> FakePhoenixTransport {
        let t = transport
        t.simulateOpen()
        flush()
        replyOk(t, to: userJoinFrame(t)!)
        return t
    }

    func userJoinFrame(_ t: FakePhoenixTransport) -> PhoenixFrame? {
        return t.frames(event: "phx_join", topic: "user:me").last
    }

    func roomJoinFrame(_ t: FakePhoenixTransport, roomId: String) -> PhoenixFrame? {
        return t.frames(event: "phx_join", topic: "room:\(roomId)").last
    }

    // MARK: Server side simulation

    func push(_ t: FakePhoenixTransport, joinRef: String?, ref: String? = nil, topic: String, event: String, payload: Any) {
        let frame = PhoenixFrame(joinRef: joinRef, ref: ref, topic: topic, event: event, payload: payload)
        t.simulateText(try! frame.encode())
        flush()
    }

    func replyOk(_ t: FakePhoenixTransport, to frame: PhoenixFrame, response: [String: Any] = [:]) {
        push(t, joinRef: frame.joinRef, ref: frame.ref, topic: frame.topic, event: "phx_reply",
             payload: ["status": "ok", "response": response])
    }

    func replyError(_ t: FakePhoenixTransport, to frame: PhoenixFrame, reason: String = "unauthorized") {
        push(t, joinRef: frame.joinRef, ref: frame.ref, topic: frame.topic, event: "phx_reply",
             payload: ["status": "error", "response": ["reason": reason]])
    }

    /// Event pushed on user:me with the current join_ref.
    func pushUser(_ t: FakePhoenixTransport, event: String, payload: Any) {
        push(t, joinRef: userJoinFrame(t)?.joinRef, topic: "user:me", event: event, payload: payload)
    }

    /// Joins a room on an already joined transport and answers the room join with ok. Returns the join frame.
    @discardableResult
    func joinRoomAndReply(_ t: FakePhoenixTransport, roomId: String) -> PhoenixFrame {
        XCTAssertTrue(socket.joinRoom(roomId: roomId))
        flush()
        let join = roomJoinFrame(t, roomId: roomId)!
        replyOk(t, to: join)
        return join
    }

    func pushRoom(_ t: FakePhoenixTransport, roomId: String, joinRef: String?, event: String, payload: Any) {
        push(t, joinRef: joinRef, topic: "room:\(roomId)", event: event, payload: payload)
    }
}
