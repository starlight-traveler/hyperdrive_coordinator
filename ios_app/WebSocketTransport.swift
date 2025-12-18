//
//  WebSocketTransport.swift
//  
//
//  Created by Ryan Paillet on 11/10/25.
//

import Foundation

final class WebSocketTransport: NSObject, RealtimeTransport, URLSessionWebSocketDelegate {
    private let url: URL
    private var task: URLSessionWebSocketTask?
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 0
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()
    private let queue = DispatchQueue(label: "ws.transport.q", qos: .userInteractive)
    private var isClosed = false
    private var heartbeatTimer: DispatchSourceTimer?
    private var backoffSeconds: Double = 1.0

    var onInboundData: ((Data) -> Void)?

    init(url: URL) {
        self.url = url
        super.init()
    }

    func connect() {
        queue.async {
            self.isClosed = false
            print("[WS] connect -> \(self.url.absoluteString)")
            self.start()
        }
    }

    func disconnect() {
        queue.async {
            self.isClosed = true
            self.heartbeatTimer?.cancel()
            print("[WS] disconnect")
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
        }
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, let t = self.task else { return }
            t.send(.data(data)) { _ in /* ignore errors; receive loop will reconnect */ }
        }
    }

    private func start() {
        guard !isClosed else { return }
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        backoffSeconds = 1.0
        pumpReceive()
        startHeartbeat()
    }

    private func pumpReceive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .data(let d): self.onInboundData?(d)
                case .string(let s): self.onInboundData?(Data(s.utf8))
                @unknown default: break
                }
                self.pumpReceive()
            case .failure(let error):
                print("[WS] receive failed: \(error.localizedDescription)")
                self.scheduleReconnect()
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 10, repeating: 10)
        t.setEventHandler { [weak self] in
            guard let self, let task = self.task else { return }
            task.sendPing { _ in }
        }
        t.resume()
        heartbeatTimer = t
    }

    private func scheduleReconnect() {
        guard !isClosed else { return }
        heartbeatTimer?.cancel()
        task?.cancel()
        task = nil
        let delay = backoffSeconds
        backoffSeconds = min(backoffSeconds * 2, 20)
        print("[WS] scheduling reconnect in \(delay)s (closed=\(isClosed))")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.start()
        }
    }

    // MARK: URLSessionWebSocketDelegate
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        print("[WS] didOpen (proto=\(protocol ?? "none"))")
        backoffSeconds = 1.0
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let reasonStr: String
        if let reason, let s = String(data: reason, encoding: .utf8) {
            reasonStr = s
        } else {
            reasonStr = "none"
        }
        print("[WS] didClose code=\(closeCode.rawValue) reason=\(reasonStr)")
        scheduleReconnect()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            print("[WS] task completed with error: \(error.localizedDescription)")
        }
    }
}
