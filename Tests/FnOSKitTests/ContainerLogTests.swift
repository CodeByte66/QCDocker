import Foundation
import Network
import os
import Testing
@testable import FnOSKit

struct ContainerLogTests {
    @Test func ownLoginTokenStaysInExactLogRequestAndIsClearedOnLogout() async throws {
        let client = FnOSClient(endpoint: URL(string: "wss://nas:5667")!, transport: try SimulatedNAS(requireOTP: true)) { request in
            #expect(request.url?.absoluteString == "https://nas:5667/docker/logs?container=test-id")
            #expect(request.httpMethod == "GET")
            #expect(request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == "fnos-token=synthetic-token")
            return FnOSContainerLogSnapshot(lines: ["ready"], isTruncated: false)
        }
        await #expect(throws: FnOSError.notAuthenticated) { try await client.logs(containerID: "test-id") }
        try await client.login(username: "tester", password: "synthetic-only", otp: "123456")
        let result = try await client.logs(containerID: "test-id")
        #expect(result.lines == ["ready"])
        try await client.logout()
        await #expect(throws: FnOSError.notAuthenticated) { try await client.logs(containerID: "test-id") }
    }

    @Test func logHTTPFailureDoesNotInvalidateMainWebSocket() async throws {
        let transport = try SimulatedNAS(requireOTP: false)
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport) { _ in
            throw FnOSError.logHTTPStatus(401)
        }
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.logHTTPStatus(401)) { try await client.logs(containerID: "test-id") }
        #expect(try await client.containers().count == 1)
        #expect(await transport.closeCount == 0)
    }

    @Test func rejectsUnsafeIDsCookiesAndHTTPOnUntrustedConnection() async throws {
        let origin = try #require(URLComponents(string: "https://nas"))
        for id in ["", "--follow", "abc/def", "abc&tail=90000", "test\n", String(repeating: "a", count: 129)] {
            #expect(throws: FnOSError.invalidLogContainerID) {
                try FnOSContainerLogSnapshot.request(origin: origin, containerID: id, token: "synthetic-token")
            }
        }
        for token in ["", "token\r\nX-Test: foo", "value; second=cookie", String(repeating: "a", count: 4097)] {
            #expect(throws: FnOSError.logAuthenticationUnavailable) {
                try FnOSContainerLogSnapshot.request(origin: origin, containerID: "test-id", token: token)
            }
        }
        let client = FnOSClient(endpoint: URL(string: "http://nas:5666")!, transport: try SimulatedNAS(requireOTP: false)) { _ in
            Issue.record("Must reject non-HTTPS before reading logs")
            throw FnOSError.logRequestFailed
        }
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.insecureConnection) { try await client.logs(containerID: "test-id") }
    }

    @Test func acceptsOnlySameURLTextSuccessAndReportsSanitizedFailures() throws {
        let url = URL(string: "https://nas/docker/logs?container=test-id")!
        func response(_ type: String, _ status: Int = 200, _ destination: URL? = nil) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: destination ?? url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type]))
        }
        try FnOSContainerLogSnapshot.validate(response("text/plain; charset=utf-8"), matching: url)
        #expect(throws: FnOSError.logUnexpectedHTML) { try FnOSContainerLogSnapshot.validate(response("text/html"), matching: url) }
        #expect(throws: FnOSError.invalidLogResponse) { try FnOSContainerLogSnapshot.validate(response("application/json"), matching: url) }
        #expect(throws: FnOSError.logHTTPStatus(302)) { try FnOSContainerLogSnapshot.validate(response("text/plain", 302), matching: url) }
        #expect(throws: FnOSError.invalidLogResponse) {
            try FnOSContainerLogSnapshot.validate(response("text/plain", 200, URL(string: "https://another-nas/docker/logs")!), matching: url)
        }
    }

    @Test func liveUpgradeUsesOnlyTheAuthenticatedOriginAndFixedReadParameters() throws {
        let origin = try #require(URLComponents(string: "https://nas:5667"))
        let request = try FnOSContainerLogSnapshot.request(origin: origin, containerID: "test-id",
                                                           token: "synthetic-token", follow: true)
        #expect(request.url?.absoluteString == "wss://nas:5667/docker/logs?container=test-id&follow=true&tail=5000")
        #expect(request.value(forHTTPHeaderField: "Origin") == "https://nas:5667")
        #expect(request.value(forHTTPHeaderField: "Cookie") == "fnos-token=synthetic-token")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
    }

    @Test func liveLogsRequireTheCurrentClientSessionAndValidContainerID() async throws {
        let client = FnOSClient(endpoint: URL(string: "https://nas:5667")!, transport: try SimulatedNAS(requireOTP: false))
        await #expect(throws: FnOSError.notAuthenticated) { try await client.followLogs(containerID: "test-id") }
        try await client.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.invalidLogContainerID) { try await client.followLogs(containerID: "test/id") }
        // The stream is lazy. Creating it cannot open the log channel before the caller iterates.
        let stream = try await client.followLogs(containerID: "test-id")
        try await client.logout()
        var iterator = stream.makeAsyncIterator()
        await #expect(throws: FnOSError.logRequestFailed) { try await iterator.next() }
        await #expect(throws: FnOSError.notAuthenticated) { try await client.followLogs(containerID: "test-id") }
    }

    @Test func preservesLogOrderAndBlankLinesWhileBoundingTheSnapshot() {
        let empty = FnOSContainerLogSnapshot.snapshot(Data(), byteLimitReached: false)
        #expect(empty == FnOSContainerLogSnapshot(lines: [], isTruncated: false))
        let multiline = FnOSContainerLogSnapshot.snapshot(Data("first\r\n\r\n中文\n".utf8), byteLimitReached: false)
        #expect(multiline == FnOSContainerLogSnapshot(lines: ["first", "", "中文"], isTruncated: false))
        let oversized = FnOSContainerLogSnapshot.snapshot(Data((0...500).map(String.init).joined(separator: "\n").utf8), byteLimitReached: false)
        #expect(oversized.lines.count == 500)
        #expect(oversized.lines.first == "1")
        #expect(oversized.lines.last == "500")
        #expect(oversized.isTruncated)
        #expect(FnOSContainerLogSnapshot.snapshot(Data("partial".utf8), byteLimitReached: true).isTruncated)
    }

    @Test func boundsLiveBatchesAndRejectsAnUnbrokenOversizedLine() throws {
        var buffer = FnOSLiveLogBuffer()
        try buffer.append(Data(String(repeating: "line\n", count: 130).utf8))
        #expect(try buffer.takeLines().count == 128)
        #expect(try buffer.takeLines() == ["line", "line"])
        try buffer.append(Data(repeating: 97, count: FnOSLiveLogConnection.byteLimit))
        #expect(try buffer.takeLines().isEmpty)
        try buffer.append(Data("x\n".utf8))
        #expect(throws: FnOSError.invalidLogResponse) { try buffer.takeLines() }
    }

    @Test func urlSessionSendsExplicitCookieAndDoesNotFollowRedirects() async throws {
        let server = try LogHTTPFixture()
        let port = try await server.start()
        defer { server.stop() }
        let origin = try #require(URLComponents(string: "http://127.0.0.1:\(port)"))
        let success = try FnOSContainerLogSnapshot.request(origin: origin, containerID: "test-id", token: "synthetic-token")
        #expect(try await FnOSContainerLogSnapshot.read(success).lines == ["synthetic line"])
        let redirect = try FnOSContainerLogSnapshot.request(origin: origin, containerID: "redirect-id", token: "synthetic-token")
        await #expect(throws: FnOSError.logHTTPStatus(302)) { try await FnOSContainerLogSnapshot.read(redirect) }
        #expect(!server.didFollowRedirect)
    }

    @Test func liveUpgradeRejectsHTTPRedirects() async throws {
        let server = try LogHTTPFixture()
        let port = try await server.start()
        defer { server.stop() }
        let origin = try #require(URLComponents(string: "http://127.0.0.1:\(port)"))
        let request = try FnOSContainerLogSnapshot.request(origin: origin, containerID: "redirect-id",
                                                           token: "synthetic-token", follow: true)
        let connection = FnOSLiveLogConnection(request: request)
        do {
            _ = try await connection.next()
            Issue.record("Expected the live upgrade to reject a redirect")
        } catch let error as FnOSError {
            #expect(error == .logHTTPStatus(302) || error == .logRequestFailed)
        }
        #expect(!server.didFollowRedirect)
    }

    @Test func liveUpgradeTimesOutWhenTheServerDoesNotRespond() async throws {
        let server = try LogHTTPFixture()
        let port = try await server.start()
        defer { server.stop() }
        let origin = try #require(URLComponents(string: "http://127.0.0.1:\(port)"))
        let request = try FnOSContainerLogSnapshot.request(origin: origin, containerID: "silent-id",
                                                           token: "synthetic-token", follow: true)
        let connection = FnOSLiveLogConnection(request: request, openingTimeout: .milliseconds(300))
        await #expect(throws: FnOSError.logOpenTimeout) { try await connection.next() }
        #expect(try await connection.next() == nil)
    }
}

private final class LogHTTPFixture: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FnOSKitTests.logHTTP")
    private let redirected = OSAllocatedUnfairLock(initialState: false)

    var didFollowRedirect: Bool { redirected.withLock { $0 } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port { continuation.resume(returning: port.rawValue) }
                    else { continuation.resume(throwing: FnOSError.invalidEndpoint) }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [self] connection in
                connection.start(queue: queue)
                receive(connection, buffered: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] chunk, _, ended, error in
            guard error == nil, let chunk, buffered.count + chunk.count <= 8192 else { connection.cancel(); return }
            let received = buffered + chunk
            let request = String(decoding: received, as: UTF8.self)
            guard request.contains("\r\n\r\n") else {
                if ended { connection.cancel() } else { receive(connection, buffered: received) }
                return
            }
            if request.hasPrefix("GET /docker/logs?container=silent-id&") {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
                return
            }
            let reply: String
            if request.hasPrefix("GET /unexpected ") {
                redirected.withLock { $0 = true }
                reply = "403 Forbidden\r\nContent-Length: 0\r\n\r\n"
            } else if !request.lowercased().contains("\r\ncookie: fnos-token=synthetic-token\r\n") {
                reply = "403 Forbidden\r\nContent-Length: 0\r\n\r\n"
            } else if request.hasPrefix("GET /docker/logs?container=redirect-id ") || request.hasPrefix("GET /docker/logs?container=redirect-id&") {
                reply = "302 Found\r\nLocation: /unexpected\r\nContent-Length: 0\r\n\r\n"
            } else {
                reply = "200 OK\r\nContent-Type: text/plain\r\nContent-Length: 15\r\n\r\nsynthetic line\n"
            }
            connection.send(content: Data(("HTTP/1.1 " + reply).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
