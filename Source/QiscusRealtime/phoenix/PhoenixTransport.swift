//
//  PhoenixTransport.swift
//  QiscusRealtime
//
//  Transport abstraction for the Phoenix socket and the URLSessionWebSocketTask implementation.
//

import Foundation

/// Callbacks from a transport. May be called from any thread; the socket hops onto its own queue.
protocol PhoenixTransportDelegate: AnyObject {
    func transportDidOpen(_ transport: PhoenixTransport)
    func transport(_ transport: PhoenixTransport, didReceiveText text: String)
    /// Called once when the connection fails or closes. Never called after close().
    func transport(_ transport: PhoenixTransport, didCloseWithError error: Error?)
}

protocol PhoenixTransport: AnyObject {
    var delegate: PhoenixTransportDelegate? { get set }
    /// Start connecting. transportDidOpen is called once the websocket handshake is done.
    func open()
    func send(_ text: String, completion: @escaping (Error?) -> Void)
    /// Close and release resources. No delegate callbacks after this call.
    func close()
}

/// A factory that throws counts as a failed connect attempt.
typealias PhoenixTransportFactory = (_ url: URL) throws -> PhoenixTransport

// MARK: - Scheduler

protocol PhoenixCancellable: AnyObject {
    func cancel()
}

/// Clock and one shot timers. The block runs on the socket queue.
protocol PhoenixScheduler: AnyObject {
    /// Monotonic time in seconds.
    var now: TimeInterval { get }
    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> PhoenixCancellable
}

final class PhoenixWorkItemTimer: PhoenixCancellable {
    private let item: DispatchWorkItem

    init(_ item: DispatchWorkItem) {
        self.item = item
    }

    func cancel() {
        item.cancel()
    }
}

final class PhoenixDispatchScheduler: PhoenixScheduler {
    private let queue: DispatchQueue

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var now: TimeInterval {
        return ProcessInfo.processInfo.systemUptime
    }

    func schedule(after delay: TimeInterval, _ block: @escaping () -> Void) -> PhoenixCancellable {
        let item = DispatchWorkItem(block: block)
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: item)
        return PhoenixWorkItemTimer(item)
    }
}

// MARK: - URLSessionWebSocketTask transport

final class PhoenixURLSessionTransport: NSObject, PhoenixTransport, URLSessionWebSocketDelegate {
    private let url: URL
    private let lock = NSLock()
    private weak var weakDelegate: PhoenixTransportDelegate?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var closed = false

    init(url: URL) {
        self.url = url
        super.init()
    }

    var delegate: PhoenixTransportDelegate? {
        get {
            lock.lock(); defer { lock.unlock() }
            return weakDelegate
        }
        set {
            lock.lock(); defer { lock.unlock() }
            weakDelegate = newValue
        }
    }

    /// The gateway must not receive an Origin header: none is set here and URLSession does not add one.
    /// The request timeout keeps its default (60 s): it must stay above the 30 s heartbeat because it can also
    /// close an idle websocket task. A hanging handshake is covered by the socket's 20 s connect watchdog.
    static func makeRequest(url: URL) -> URLRequest {
        return URLRequest(url: url)
    }

    func open() {
        lock.lock()
        guard !closed, task == nil else {
            lock.unlock()
            return
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.qiscus.realtime.phoenix.urlsession"
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        let task = session.webSocketTask(with: PhoenixURLSessionTransport.makeRequest(url: url))
        self.session = session
        self.task = task
        lock.unlock()
        task.resume()
    }

    func send(_ text: String, completion: @escaping (Error?) -> Void) {
        lock.lock()
        let task = self.task
        lock.unlock()
        guard let current = task else {
            completion(URLError(.networkConnectionLost))
            return
        }
        current.send(.string(text)) { error in
            completion(error)
        }
    }

    func close() {
        lock.lock()
        closed = true
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        lock.unlock()
        task?.cancel(with: .goingAway, reason: nil)
        // URLSession retains its delegate until invalidated.
        session?.invalidateAndCancel()
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol negotiatedProtocol: String?) {
        guard isCurrent(webSocketTask) else { return }
        delegate?.transportDidOpen(self)
        receiveLoop(webSocketTask)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard isCurrent(webSocketTask) else { return }
        finish(error: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let webSocketTask = task as? URLSessionWebSocketTask, isCurrent(webSocketTask) else { return }
        finish(error: error)
    }

    // MARK: Private

    private func isCurrent(_ candidate: URLSessionWebSocketTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed && task === candidate
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self, weak task] result in
            guard let self = self, let task = task, self.isCurrent(task) else { return }
            switch result {
            case .failure(let error):
                self.finish(error: error)
            case .success(let message):
                switch message {
                case .string(let text):
                    self.delegate?.transport(self, didReceiveText: text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.delegate?.transport(self, didReceiveText: text)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop(task)
            }
        }
    }

    /// Reports the end of the connection once.
    private func finish(error: Error?) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let task = self.task
        let session = self.session
        let delegate = self.weakDelegate
        self.task = nil
        self.session = nil
        lock.unlock()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        delegate?.transport(self, didCloseWithError: error)
    }

    deinit {
        session?.invalidateAndCancel()
    }
}
