import Foundation

public struct FnOSContainerLogSnapshot: Sendable, Equatable {
    public let lines: [String]
    public let isTruncated: Bool

    public init(lines: [String], isTruncated: Bool) {
        self.lines = lines
        self.isTruncated = isTruncated
    }

    private static let byteLimit = 1_048_576
    private static let lineLimit = 500

    static func request(origin: URLComponents, containerID: String, token: String, follow: Bool = false) throws -> URLRequest {
        guard let first = containerID.utf8.first, first != 45, containerID.utf8.count <= 128,
              containerID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }) else {
            throw FnOSError.invalidLogContainerID
        }
        // Cookie octets only. A malformed token must never change the request header syntax.
        guard !token.isEmpty, token.utf8.count <= 4096,
              token.utf8.allSatisfy({ (33...126).contains($0) && ![34, 44, 59, 92].contains($0) }) else {
            throw FnOSError.logAuthenticationUnavailable
        }
        var components = origin
        components.path = "/docker/logs"
        components.queryItems = [URLQueryItem(name: "container", value: containerID)]
        if follow {
            components.scheme = components.scheme == "https" ? "wss" : "ws"
            components.queryItems?.append(contentsOf: [URLQueryItem(name: "follow", value: "true"),
                                                        URLQueryItem(name: "tail", value: "5000")])
        }
        guard let url = components.url else { throw FnOSError.invalidEndpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("fnos-token=\(token)", forHTTPHeaderField: "Cookie")
        if follow {
            var requestOrigin = origin
            requestOrigin.path = ""
            request.setValue(requestOrigin.url?.absoluteString, forHTTPHeaderField: "Origin")
        } else {
            request.setValue("text/plain", forHTTPHeaderField: "Accept")
        }
        return request
    }

    static func read(_ request: URLRequest) async throws -> Self {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        try validate(response, matching: request.url)
        var data = Data()
        for try await byte in bytes {
            if data.count == byteLimit { return snapshot(data, byteLimitReached: true) }
            data.append(byte)
        }
        return snapshot(data, byteLimitReached: false)
    }

    static func validate(_ response: URLResponse, matching url: URL?) throws {
        guard let http = response as? HTTPURLResponse, http.url == url else { throw FnOSError.invalidLogResponse }
        guard http.statusCode == 200 else { throw FnOSError.logHTTPStatus(http.statusCode) }
        if http.mimeType?.lowercased() == "text/html" { throw FnOSError.logUnexpectedHTML }
        guard http.mimeType?.lowercased() == "text/plain" else { throw FnOSError.invalidLogResponse }
    }

    static func snapshot(_ data: Data, byteLimitReached: Bool) -> Self {
        guard !data.isEmpty else { return Self(lines: [], isTruncated: byteLimitReached) }
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var rows = text.split(separator: "\n", omittingEmptySubsequences: false)
        if rows.last?.isEmpty == true { rows.removeLast() }
        return Self(lines: rows.suffix(lineLimit).map(String.init), isTruncated: byteLimitReached || rows.count > lineLimit)
    }
}
