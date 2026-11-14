import Foundation

public enum QuickConnectError: LocalizedError, Equatable, Sendable {
    case invalidID, invalidResponse, unavailable(Int), unsafeRoute

    public var errorDescription: String? {
        switch self {
        case .invalidID: "请输入有效的 QuickConnect ID。"
        case .invalidResponse: "QuickConnect 返回了无法识别的中继信息。"
        case .unavailable(let code): "QuickConnect 中继不可用（错误码 \(code)）。"
        case .unsafeRoute: "QuickConnect 返回了不受支持的中继地址。"
        }
    }
}

public enum QuickConnect {
    typealias Transport = @Sendable (URLRequest, Int?) async throws -> (Data, HTTPURLResponse)

    private static let discoveryURL = URL(string: "https://global.quickconnect.to/Serv.php")!
    private static let chinaDiscoveryURL = URL(string: "https://global.quickconnect.cn/Serv.php")!
    private static let pingPath = "/webman/pingpong.cgi"
    private static let portalPingPath = "/webman/pingpong.cgi?action=cors&quickconnect=true"
    private static let discoveryLimit = 256 * 1024

    public static func normalizedID(_ input: String) throws -> String {
        let id = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isDNSLabel(id), let first = id.utf8.first, isLetter(first) else {
            throw QuickConnectError.invalidID
        }
        return id.lowercased()
    }

    public static func client(for id: String) async throws -> SynologyClient {
        let discovery = QuickConnectSession(retainCookies: false, timeout: 12)
        let relay = QuickConnectSession(retainCookies: true, timeout: 60)
        return try await client(for: id, discovery: discovery.send, relay: relay.send)
    }

    static func client(for input: String, discovery: Transport, relay: @escaping Transport) async throws -> SynologyClient {
        let id = try normalizedID(input)
        let server: DiscoveryResponse
        do {
            server = try await lookup(id, command: .serverInfo, at: discoveryURL, using: discovery)
        } catch QuickConnectError.unavailable(4) {
            server = try await lookup(id, command: .serverInfo, at: chinaDiscoveryURL, using: discovery)
        } catch let error as URLError where [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
            server = try await lookup(id, command: .serverInfo, at: chinaDiscoveryURL, using: discovery)
        }
        guard let control = server.env?.controlHost else { throw QuickConnectError.invalidResponse }
        guard let controlDomain = quickConnectDomain(for: control),
              let controlURL = URL(string: "https://\(control.lowercased())/Serv.php") else {
            throw QuickConnectError.unsafeRoute
        }
        let tunnel = try await lookup(id, command: .tunnel, at: controlURL, using: discovery)
        guard let region = tunnel.env?.relayRegion else { throw QuickConnectError.invalidResponse }
        var relayDomain = controlDomain
        if let relayControl = tunnel.env?.controlHost {
            guard let domain = quickConnectDomain(for: relayControl) else { throw QuickConnectError.unsafeRoute }
            relayDomain = domain
        }
        let path = tunnel.server?.pingPath ?? portalPingPath
        guard isDNSLabel(region), [pingPath, portalPingPath].contains(path),
              let origin = URL(string: "https://\(id).\(region.lowercased()).\(relayDomain)"),
              let pingURL = URL(string: path, relativeTo: origin)?.absoluteURL else {
            throw QuickConnectError.unsafeRoute
        }

        var ping = URLRequest(url: pingURL, timeoutInterval: 8)
        ping.httpMethod = "GET"
        let (_, response) = try await send(ping, to: origin, using: relay, isPing: true)
        try checkStatus(response)
        return SynologyClient(endpoint: origin, composeTransport: { request in
            try await send(request, to: origin, using: relay, maximumBytes: SynologyClient.maximumComposeResponseBytes)
        }) { request in
            try await send(request, to: origin, using: relay)
        }
    }

    private enum Command: String {
        case serverInfo = "get_server_info"
        case tunnel = "request_tunnel"
    }

    private struct DiscoveryResponse: Decodable {
        struct Environment: Decodable {
            let controlHost: String?
            let relayRegion: String?
            enum CodingKeys: String, CodingKey {
                case controlHost = "control_host"
                case relayRegion = "relay_region"
            }
        }
        struct Server: Decodable {
            let pingPath: String?
            enum CodingKeys: String, CodingKey { case pingPath = "pingpong_path" }
        }
        let errno: Int
        let env: Environment?
        let server: Server?
    }

    // The maintained N4S4 client documents this relay exchange; see its QuickConnect transport tests.
    private static func lookup(_ id: String, command: Command, at url: URL,
                               using transport: Transport) async throws -> DiscoveryResponse {
        let payload: [String: Any] = [
            "version": 1, "command": command.rawValue, "id": "mainapp_https", "serverID": id,
            "stop_when_error": false, "stop_when_success": command == .tunnel, "is_gofile": false, "path": ""
        ]
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [payload])
        try Task.checkCancellation()
        let (data, response) = try await transport(request, discoveryLimit)
        guard response.url == url else { throw QuickConnectError.unsafeRoute }
        try checkStatus(response)
        guard data.count <= discoveryLimit,
              let replies = try? JSONDecoder().decode([DiscoveryResponse].self, from: data),
              replies.count == 1, let reply = replies.first else {
            throw QuickConnectError.invalidResponse
        }
        guard reply.errno == 0 else { throw QuickConnectError.unavailable(reply.errno) }
        return reply
    }

    private static func send(_ request: URLRequest, to origin: URL, using transport: Transport,
                             isPing: Bool = false, maximumBytes: Int? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == origin.host, components.port == nil,
              components.user == nil, components.password == nil, components.fragment == nil,
              isPing || components.query == nil else {
            throw QuickConnectError.unsafeRoute
        }
        var request = request
        request.setValue(origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue(origin.absoluteString, forHTTPHeaderField: "Referer")
        try Task.checkCancellation()
        let result = try await transport(request, isPing ? discoveryLimit : maximumBytes)
        guard result.1.url == url else { throw QuickConnectError.unsafeRoute }
        return result
    }

    private static func checkStatus(_ response: HTTPURLResponse) throws {
        guard (200..<300).contains(response.statusCode) else { throw SynologyError.httpStatus(response.statusCode) }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func quickConnectDomain(for control: String) -> String? {
        let labels = control.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 3, labels.allSatisfy({ isDNSLabel(String($0)) }),
              labels[1].lowercased() == "quickconnect" else {
            return nil
        }
        let region = labels[2].lowercased()
        guard region == "to" || region == "cn" else { return nil }
        return "quickconnect.\(region)"
    }

    private static func isDNSLabel(_ value: String) -> Bool {
        let bytes = value.utf8
        return (1...63).contains(bytes.count) && bytes.first != 45 && bytes.last != 45
            && bytes.allSatisfy { isLetter($0) || (48...57).contains($0) || $0 == 45 }
    }
}

private final class QuickConnectSession: Sendable {
    private let session: URLSession

    init(retainCookies: Bool, timeout: TimeInterval) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = retainCookies
        if !retainCookies { config.httpCookieStorage = nil }
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, limit: Int?) async throws -> (Data, HTTPURLResponse) {
        if let limit {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw QuickConnectError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { return (Data(), http) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw QuickConnectError.invalidResponse }
                data.append(byte)
            }
            return (data, http)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw QuickConnectError.invalidResponse }
        return (data, http)
    }
}
