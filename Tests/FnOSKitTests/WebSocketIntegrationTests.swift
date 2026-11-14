import Foundation
import Network
import Testing
@testable import FnOSKit

struct WebSocketIntegrationTests {
    @Test func imageStreamSharesCorrelationAndCompletionRules() async throws {
        let response = try await stream([
            #"{"reqid":"other","result":"succ"}"#,
            #"{"reqid":"wanted","result":"doing","rsp":[{"Id":"image-one","RepoTags":["example:1"]}]}"#,
            #"{"reqid":"wanted","rsp":[{"Id":"image-two","RepoTags":null}]}"#,
            #"{"reqid":"wanted","result":"succ"}"#
        ], collecting: .images)
        let images = try FnOSImageDecoder.images(FnOSClient.response(response, matching: "wanted"))
        #expect(images.map(\.id) == ["image-one", "image-two"])
        let empty = try await stream([#"{"reqid":"wanted","result":"succ"}"#], collecting: .images)
        #expect(try FnOSImageDecoder.images(FnOSClient.response(empty, matching: "wanted")).isEmpty)
    }

    @Test func containerStreamCollectsMatchingFramesThroughTerminalSuccess() async throws {
        let frames = [
            #"{"res":"pong"}"#,
            #"{"reqid":"other","result":"succ","rsp":[{"Id":"wrong"}]}"#,
            #"{"reqid":"wanted","result":"doing"}"#,
            #"{"reqid":"wanted","rsp":[{"Id":"one","Names":["/one"],"Image":"test:1","State":"running"}]}"#,
            #"{"reqid":"wanted","result":"doing","rsp":[{"Id":"two","Names":["/two"],"Image":"test:2","State":"exited"}]}"#,
            #"{"reqid":"wanted","result":"succ","rsp":[{"Id":"three","Names":["/three"],"Image":"test:3","State":"running"}]}"#
        ]
        let server = try LoopbackWebSocket { _ in frames }
        let port = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/websocket?type=main")!)
        for _ in 0..<2 {
            let response = try await transport.exchange(#"{"reqid":"wanted"}"#, matching: "wanted", collecting: .containers)
            let object = try FnOSClient.response(response, matching: "wanted")
            #expect(try FnOSClient.decodeContainers(object).map(\.id) == ["one", "two", "three"])
        }
        await transport.close()
    }

    @Test func containerStreamAllowsTerminalSuccessWithoutPayloadAndEmptyLists() async throws {
        for frames in [
            [#"{"reqid":"wanted","result":"succ"}"#],
            [#"{"reqid":"wanted","result":"doing"}"#, #"{"reqid":"wanted","result":"succ"}"#],
            [#"{"reqid":"wanted","result":"succ","rsp":[]}"#],
            [#"{"reqid":"wanted","rsp":[]}"#, #"{"reqid":"wanted","result":"succ"}"#]
        ] {
            let response = try await stream(frames)
            #expect(try FnOSClient.decodeContainers(FnOSClient.response(response, matching: "wanted")).isEmpty)
        }
        let response = try await stream([
            #"{"reqid":"wanted","rsp":[{"Id":"one","Names":["/one"],"Image":"test:1","State":"running"}]}"#,
            #"{"reqid":"wanted","result":"succ"}"#
        ])
        #expect(try FnOSClient.decodeContainers(FnOSClient.response(response, matching: "wanted")).count == 1)
    }

    @Test func containerStreamFailureNeverReturnsPartialList() async throws {
        await #expect(throws: FnOSError.rejected(4352)) {
            try await stream([
                #"{"reqid":"wanted","result":"doing","rsp":[{"Id":"partial"}]}"#,
                #"{"reqid":"wanted","result":"fail","errno":4352}"#
            ])
        }
    }

    @Test func containerStreamRejectsMalformedRowsAndUnknownResults() async throws {
        for frame in [
            #"{"reqid":"wanted","result":"succ","rsp":null}"#,
            #"{"reqid":"wanted","result":"doing","rsp":{}}"#,
            #"{"reqid":"wanted","rsp":[1]}"#,
            #"{"reqid":"wanted","result":"unrecognized","rsp":[]}"#,
            #"{"reqid":"wanted","result":true,"rsp":[]}"#,
            #"{"reqid":"wanted"}"#
        ] {
            do {
                _ = try await stream([#"{"reqid":"wanted","rsp":[]}"#, frame])
                Issue.record("Malformed container stream unexpectedly succeeded")
            } catch FnOSError.containerResponseMismatch(let shape) {
                #expect(shape.contains("container-stream"))
                #expect(!shape.contains("unrecognized"))
            }
        }
    }

    @Test func containerStreamWithoutTerminalSuccessTimesOut() async throws {
        await #expect(throws: FnOSError.timeout) {
            try await stream([
                #"{"reqid":"wanted","result":"doing","rsp":[]}"#,
                #"{"reqid":"other","result":"succ"}"#,
                #"{"result":"succ"}"#
            ], timeout: .milliseconds(300))
        }
    }

    @Test func containerStreamEnforcesCumulativeByteLimit() async throws {
        // Each frame fits the WebSocket limit; together they must not be retained indefinitely.
        let padding = String(repeating: "x", count: 4 * 1024 * 1024)
        let frame = #"{"reqid":"wanted","result":"doing","rsp":[{"Id":""# + padding + #""}]}"#
        do {
            _ = try await stream([frame, frame, #"{"reqid":"wanted","result":"succ"}"#])
            Issue.record("Oversized aggregate unexpectedly succeeded")
        } catch FnOSError.containerResponseMismatch(let shape) {
            #expect(shape == "container-stream: cumulative response exceeds 8 MiB")
        }
    }

    @Test func singleResponseModeStillReturnsFirstMatchingFrame() async throws {
        let intermediate = #"{"reqid":"wanted","result":"doing","rsp":[]}"#
        let response = try await stream([intermediate, #"{"reqid":"wanted","result":"succ"}"#], collecting: nil)
        #expect(String(decoding: response, as: UTF8.self) == intermediate)
    }

    private func stream(_ frames: [String], timeout: Duration = .seconds(5), collecting: FnOSListStream? = .containers) async throws -> Data {
        let server = try LoopbackWebSocket { _ in frames }
        let port = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/websocket?type=main")!, requestTimeout: timeout)
        do {
            let result = try await transport.exchange(#"{"reqid":"wanted"}"#, matching: "wanted", collecting: collecting)
            await transport.close()
            return result
        } catch {
            await transport.close()
            throw error
        }
    }

    @Test func actualURLSessionFiltersPushesAndWrongRequestIDs() async throws {
        let server = try LoopbackWebSocket { message in
            [#"{"res":"pong"}"#, #"{"reqid":"other","result":"fail"}"#, message]
        }
        let port = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/websocket?type=main")!)
        let expected = #"{"reqid":"wanted","result":"succ"}"#
        let received = try await transport.exchange(expected, matching: "wanted")
        #expect(String(decoding: received, as: UTF8.self) == expected)
        let second = try await transport.exchange(expected, matching: "wanted")
        #expect(received == second)
        await transport.close()
    }

    @Test func actualURLSessionTimeoutClosesPendingReceive() async throws {
        let server = try LoopbackWebSocket { _ in [] }
        let port = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/websocket?type=main")!, requestTimeout: .milliseconds(300))
        await #expect(throws: FnOSError.timeout) {
            try await transport.exchange(#"{"reqid":"wanted","req":"test"}"#, matching: "wanted")
        }
        await transport.close()
    }

    @Test func actualURLSessionCancellationDoesNotWaitForTimeout() async throws {
        let server = try LoopbackWebSocket { _ in [] }
        let port = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport(url: URL(string: "ws://127.0.0.1:\(port)/websocket?type=main")!)
        let request = Task { try await transport.exchange(#"{"reqid":"wanted","req":"test"}"#, matching: "wanted", collecting: .containers) }
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        let result = await request.result
        if case .success = result { Issue.record("Cancelled request unexpectedly succeeded") }
        await transport.close()
    }

    @Test(arguments: [true, false]) func liveLogsPreserveSplitUTF8AndFinishCleanly(useLogoutFrame: Bool) async throws {
        let unicode = Array("中文".utf8)
        let frames: [(NWProtocolWebSocket.Opcode, Data)] = [
            (.binary, Data("first\r\n\r\n".utf8) + Data(unicode.prefix(2))),
            (.binary, Data(unicode.dropFirst(2)) + Data("\r\n\u{1b}[0K\r\nlast".utf8)),
            useLogoutFrame ? (.binary, Data("\r\n\u{1b}[?2004l\rlogout\r\n".utf8)) : (.close, Data())
        ]
        let server = try LoopbackWebSocket(onOpen: frames) { _ in
            Issue.record("Log streaming must not send application messages")
            return []
        }
        let port = try await server.start()
        defer { server.stop() }
        let connection = try liveConnection(port: port)
        #expect(try await connection.next() == .connected)
        #expect(try await connection.next() == .lines(["first", ""]))
        #expect(try await connection.next() == .lines(["中文"]))
        #expect(try await connection.next() == .lines(["last"]))
        #expect(try await connection.next() == nil)
    }

    @Test func cancellingLiveLogsEndsAQuietReceive() async throws {
        let server = try LoopbackWebSocket(onOpen: []) { _ in [] }
        let port = try await server.start()
        defer { server.stop() }
        let connection = try liveConnection(port: port)
        #expect(try await connection.next() == .connected)
        let receive = Task { try await connection.next() }
        try await Task.sleep(for: .milliseconds(100))
        receive.cancel()
        await #expect(throws: CancellationError.self) { try await receive.value }
        #expect(try await connection.next() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func liveLogsReceiveRowsProducedAfterSubscription() async throws {
        let server = try LoopbackWebSocket(onOpen: [(.binary, Data("first\r\n".utf8))]) { _ in
            Issue.record("Live log subscriptions must be passive")
            return []
        }
        let port = try await server.start()
        defer { server.stop() }
        let connection = try liveConnection(port: port)

        try #require(await connection.next() == .connected)
        try #require(await connection.next() == .lines(["first"]))
        try #require(server.finishLiveLogs(with: "second\r\n"))
        #expect(try await connection.next() == .lines(["second"]))
        #expect(try await connection.next() == nil)
    }

    private func liveConnection(port: UInt16) throws -> FnOSLiveLogConnection {
        let origin = try #require(URLComponents(string: "http://127.0.0.1:\(port)"))
        return try FnOSLiveLogConnection(request: FnOSContainerLogSnapshot.request(origin: origin, containerID: "test-id",
                                                                                  token: "synthetic-token", follow: true))
    }

    @Test func nonHandshakeCannotBypassSuccessMarkerWithPublicKey() throws {
        let response = Data(#"{"reqid":"a","pub":"unrelated"}"#.utf8)
        #expect(throws: FnOSError.invalidResponse) { try FnOSClient.response(response, matching: "a") }
        #expect(try FnOSClient.response(response, matching: "a", handshake: true)["pub"] as? String == "unrelated")
    }
}

// All mutable server state is confined to queue; Network objects permit cross-thread cancellation.
private final class LoopbackWebSocket: @unchecked Sendable {
    private let queue = DispatchQueue(label: "FnOSKitTests.loopback")
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private let openingFrames: [(NWProtocolWebSocket.Opcode, Data)]?
    private let respond: @Sendable (String) -> [String]

    init(onOpen: [(NWProtocolWebSocket.Opcode, Data)]? = nil, respond: @escaping @Sendable (String) -> [String]) throws {
        openingFrames = onOpen
        self.respond = respond
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        if onOpen != nil {
            websocket.setClientRequestHandler(queue) { _, headers in
                let accepted = headers.contains { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame && $0.value == "fnos-token=synthetic-token" }
                return .init(status: accepted ? .accept : .reject, subprotocol: nil)
            }
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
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
                connections.append(connection)
                if let openingFrames {
                    connection.stateUpdateHandler = { state in
                        guard case .ready = state else { return }
                        connection.stateUpdateHandler = nil
                        for (opcode, payload) in openingFrames {
                            let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
                            if opcode == .close { metadata.closeCode = .protocolCode(.normalClosure) }
                            Self.send(payload, metadata: metadata, over: connection)
                        }
                    }
                }
                connection.start(queue: queue)
                receive(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    func finishLiveLogs(with text: String) -> Bool {
        queue.sync {
            guard connections.count == 1, let connection = connections.first else { return false }
            Self.send(Data(text.utf8), metadata: .init(opcode: .binary), over: connection)
            let closing = NWProtocolWebSocket.Metadata(opcode: .close)
            closing.closeCode = .protocolCode(.normalClosure)
            Self.send(Data(), metadata: closing, over: connection)
            return true
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [self] bytes, context, _, error in
            guard error == nil else { return }
            if let bytes,
               let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               metadata.opcode == .text || (openingFrames != nil && metadata.opcode == .binary) {
                for reply in respond(String(decoding: bytes, as: UTF8.self)) {
                    let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
                    Self.send(Data(reply.utf8), metadata: metadata, over: connection)
                }
            }
            receive(connection)
        }
    }

    private static func send(_ bytes: Data, metadata: NWProtocolWebSocket.Metadata, over connection: NWConnection) {
        connection.send(content: bytes, contentContext: .init(identifier: "reply", metadata: [metadata]),
                        isComplete: true, completion: .contentProcessed { _ in })
    }
}
