import Foundation

public enum FnOSLiveLogEvent: Sendable, Equatable {
    case connected
    case lines([String])
}

actor FnOSLiveLogConnection {
    static let byteLimit = 256 * 1024
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let handshake: AsyncThrowingStream<Void, Error>
    private let handshakeResult: AsyncThrowingStream<Void, Error>.Continuation
    private let openingTimeout: Duration
    private var started = false
    private var finished = false
    private var buffer = FnOSLiveLogBuffer()

    init(request: URLRequest, openingTimeout: Duration = .seconds(15)) {
        let events = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        handshake = events.stream
        handshakeResult = events.continuation
        self.openingTimeout = openingTimeout
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        // A quiet, connected container can legitimately go a long time between log messages.
        config.timeoutIntervalForResource = .greatestFiniteMagnitude
        session = URLSession(configuration: config, delegate: RejectRedirects(handshake: events.continuation), delegateQueue: nil)
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = Self.byteLimit
    }

    func next() async throws -> FnOSLiveLogEvent? {
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                guard !finished else { return nil }
                if !started {
                    started = true
                    socket.resume()
                    let deadline = Task { [openingTimeout, handshakeResult] in
                        do {
                            try await Task.sleep(for: openingTimeout)
                            handshakeResult.finish(throwing: FnOSError.logOpenTimeout)
                        } catch {}
                    }
                    defer { deadline.cancel() }
                    for try await _ in handshake {
                        try Task.checkCancellation()
                        return .connected
                    }
                    try Task.checkCancellation()
                    if let response = socket.response as? HTTPURLResponse {
                        if response.mimeType?.lowercased() == "text/html" { throw FnOSError.logUnexpectedHTML }
                        throw FnOSError.logHTTPStatus(response.statusCode)
                    }
                    throw FnOSError.logRequestFailed
                }
                while true {
                    let lines = try buffer.takeLines()
                    if !lines.isEmpty { return .lines(lines) }
                    let message = try await socket.receive()
                    let data: Data
                    switch message {
                    case .data(let bytes): data = bytes
                    case .string(let text): data = Data(text.utf8)
                    @unknown default: throw FnOSError.invalidLogResponse
                    }
                    if data == Self.logoutFrame { return end() }
                    try buffer.append(data)
                }
            } catch {
                if Task.isCancelled {
                    _ = end()
                    throw CancellationError()
                }
                if !(error is FnOSError), socket.closeCode == .normalClosure { return end() }
                _ = end()
                throw (error as? FnOSError) ?? FnOSError.logRequestFailed
            }
        } onCancel: {
            cancel()
        }
    }

    private static let logoutFrame = Data("\r\n\u{1b}[?2004l\rlogout\r\n".utf8)

    private func end() -> FnOSLiveLogEvent? {
        finished = true
        let tail = buffer.takeTail()
        cancel()
        return tail.map { .lines([$0]) }
    }

    nonisolated func cancel() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    deinit { cancel() }
}

struct FnOSLiveLogBuffer {
    private var bytes = Data()

    mutating func append(_ chunk: Data) throws {
        guard chunk.count <= FnOSLiveLogConnection.byteLimit,
              bytes.count + chunk.count <= 2 * FnOSLiveLogConnection.byteLimit else {
            throw FnOSError.invalidLogResponse
        }
        bytes.append(chunk)
    }

    mutating func takeLines() throws -> [String] {
        var lines: [String] = []
        var start = bytes.startIndex
        for index in bytes.indices where bytes[index] == 10 {
            guard index - start <= FnOSLiveLogConnection.byteLimit else { throw FnOSError.invalidLogResponse }
            let text = bytes[start..<index]
            if let line = Self.plainText(text) { lines.append(line) }
            start = bytes.index(after: index)
            if lines.count == 128 { break }
        }
        if lines.count < 128, bytes.endIndex - start > FnOSLiveLogConnection.byteLimit {
            throw FnOSError.invalidLogResponse
        }
        bytes.removeSubrange(..<start)
        return lines
    }

    mutating func takeTail() -> String? {
        defer { bytes.removeAll() }
        return bytes.isEmpty ? nil : Self.plainText(bytes)
    }

    private static func plainText(_ data: Data) -> String? {
        let original = String(decoding: data, as: UTF8.self)
        // The log endpoint uses a PTY. Discard display escapes rather than interpreting terminal actions.
        let text = original.replacingOccurrences(of: #"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[ -/]*[0-~])"#, with: "", options: .regularExpression)
            .unicodeScalars.filter { scalar in
                scalar == "\t" || (scalar.value >= 32 && !(127...159).contains(scalar.value))
            }
        if text.isEmpty, original.contains("\u{1b}") { return nil }
        return String(String.UnicodeScalarView(text))
    }
}
