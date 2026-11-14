import Foundation

final class RejectRedirects: NSObject, URLSessionWebSocketDelegate, Sendable {
    private let handshake: AsyncThrowingStream<Void, Error>.Continuation?

    init(handshake: AsyncThrowingStream<Void, Error>.Continuation? = nil) {
        self.handshake = handshake
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol negotiatedProtocol: String?) {
        handshake?.yield(())
        handshake?.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if (error as? URLError)?.code == .timedOut, task.response == nil {
            handshake?.finish(throwing: FnOSError.logOpenTimeout)
        } else {
            handshake?.finish()
        }
    }
}

actor WebSocketTransport: FnOSTransport {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let requestTimeout: Duration
    private var busy = false
    private var heartbeat: Task<Void, Never>?

    init(url: URL, requestTimeout: Duration = .seconds(20)) {
        self.requestTimeout = requestTimeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 8 * 1024 * 1024
        socket.resume()
    }

    func exchange(_ message: String, matching requestID: String, collecting: FnOSListStream? = nil) async throws -> Data {
        guard !busy else { throw FnOSError.busy }
        busy = true
        defer { busy = false }
        let socket = socket
        let requestTimeout = collecting == .composeAction ? max(requestTimeout, .seconds(180)) : requestTimeout
        if heartbeat == nil {
            heartbeat = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(25))
                        try await socket.send(.string("{\"req\":\"ping\"}"))
                    }
                } catch { socket.cancel(with: .goingAway, reason: nil) }
            }
        }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await withTaskCancellationHandler {
                        try await socket.send(.string(message))
                        var accumulator = ListResponseAccumulator(kind: collecting ?? .containers)
                        while true {
                            try Task.checkCancellation()
                            let received = try await socket.receive()
                            let bytes: Data
                            switch received {
                            case .data(let data): bytes = data
                            case .string(let text): bytes = Data(text.utf8)
                            @unknown default: throw FnOSError.invalidResponse
                            }
                            struct ID: Decodable { var reqid: String? }
                            guard let envelope = try? JSONDecoder().decode(ID.self, from: bytes) else { throw FnOSError.invalidResponse }
                            if envelope.reqid == requestID {
                                if collecting == nil { return bytes }
                                if let completed = try accumulator.append(bytes, matching: requestID) { return completed }
                            }
                            // Unsolicited notifications and replies to other requests are not this response.
                        }
                    } onCancel: {
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                }
                group.addTask {
                    try await Task.sleep(for: requestTimeout)
                    throw FnOSError.timeout
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw FnOSError.invalidResponse }
                return result
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    deinit {
        heartbeat?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func close() async {
        heartbeat?.cancel()
        heartbeat = nil
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// Only matched terminal success can complete a streamed request.
struct ListResponseAccumulator {
    let kind: FnOSListStream
    static let maximumBytes = 8 * 1024 * 1024
    private var receivedBytes = 0
    private var rows: [[String: Any]] = []

    mutating func append(_ bytes: Data, matching requestID: String) throws -> Data? {
        guard bytes.count <= Self.maximumBytes - receivedBytes else {
            throw mismatch("stream: cumulative response exceeds 8 MiB")
        }
        receivedBytes += bytes.count
        guard let frame = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              frame["reqid"] as? String == requestID else { throw FnOSError.invalidResponse }
        let result = frame["result"] as? String
        if result == "fail" {
            // Preserve the server's failure code and discard all previously received rows.
            _ = try FnOSClient.response(bytes, matching: requestID)
        }
        if kind == .composeAction {
            if result == "succ" { return bytes }
            if result == "doing" || (result == nil && frame["rsp"] != nil) { return nil }
            throw FnOSError.invalidResponse
        }
        if kind == .files {
            return try appendFiles(frame, requestID: requestID)
        }
        guard result == "succ" || result == "doing" || (frame["result"] == nil && frame["rsp"] != nil) else {
            throw mismatch("stream-envelope: " + (kind == .containers ? FnOSClient.containerResponseShape(frame) : "invalid result marker"))
        }
        if let payload = frame["rsp"] {
            guard let batch = payload as? [[String: Any]] else {
                throw mismatch("stream-rows: " + (kind == .containers ? FnOSClient.containerResponseShape(frame) : "rsp must be an object array"))
            }
            rows.append(contentsOf: batch)
        }
        guard result == "succ" else { return nil }
        let completed = try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ", "rsp": rows])
        guard completed.count <= Self.maximumBytes else {
            throw mismatch("stream: cumulative response exceeds 8 MiB")
        }
        return completed
    }

    private func mismatch(_ message: String) -> FnOSError {
        kind == .containers ? .containerResponseMismatch("container-" + message) : .imageResponseMismatch("image-" + message)
    }

    private mutating func appendFiles(_ frame: [String: Any], requestID: String) throws -> Data? {
        let result = frame["result"] as? String
        let code = (frame["errno"] as? NSNumber)?.intValue
        if let code, code != 0 { throw FnOSError.rejected(code) }
        if let value = frame["files"] ?? frame["data"] {
            guard let batch = value as? [[String: Any]] else { throw FnOSError.invalidResponse }
            rows.append(contentsOf: batch)
        }
        if result == "succ" || (result == nil && code == 0) {
            return try JSONSerialization.data(withJSONObject: ["reqid": requestID, "result": "succ", "rsp": rows])
        }
        guard result == "doing" || (result == nil && (frame["files"] != nil || frame["data"] != nil)) else {
            throw FnOSError.invalidResponse
        }
        return nil
    }
}
