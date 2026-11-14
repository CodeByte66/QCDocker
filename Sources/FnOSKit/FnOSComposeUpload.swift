import Foundation
import CryptoKit

enum FnOSComposeUpload {
    static let filename = "docker-compose.yml"

    static func isVolumePath(_ path: String) -> Bool {
        path.range(of: #"\A/vol[1-9][0-9]*/"#, options: .regularExpression) != nil
    }

    static func isHeaderToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 4_096 &&
        token.utf8.allSatisfy { (33...126).contains($0) && ![34, 44, 59, 92].contains($0) }
    }

    static func freshUploadName(_ check: [String: Any]) throws -> String {
        for field in ["skip", "completed", "from"] {
            if let value = check[field], !(value is NSNull) {
                guard let number = value as? NSNumber, number.doubleValue == 0 else {
                    throw FnOSError.composeUploadRejected
                }
            }
        }
        guard let value = check["uploadName"], !(value is NSNull) else { return filename }
        guard let name = value as? String,
              name == filename || name.range(of: #"\Adocker-compose\.yml\.?(?:~#|~@)[0-9]{1,20}\z"#, options: .regularExpression) != nil else {
            throw FnOSError.composeUploadRejected
        }
        return name
    }

    static func request(origin: URLComponents, folder: String, uploadName: String, data: Data, token: String, secret: Data) throws -> URLRequest {
        var url = origin
        url.path = "/upload"
        guard let destination = url.url else { throw FnOSError.invalidEndpoint }
        // Match encodeURI. The HTTP header and the signature must use identical bytes.
        let uri = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'();,/?:@&=+$#")
        guard let path = (folder + "/" + uploadName).addingPercentEncoding(withAllowedCharacters: uri) else {
            throw FnOSError.invalidResponse
        }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(path.utf8), using: SymmetricKey(data: secret))
        let boundary = UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"trim-upload-file\"; filename=\"\(filename)\"\r\nContent-Type: text/yaml\r\n\r\n".utf8)
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(path, forHTTPHeaderField: "Trim-Path")
        request.setValue("0", forHTTPHeaderField: "Trim-From")
        request.setValue("0", forHTTPHeaderField: "Trim-Overwrite")
        request.setValue(String(Int64(Date().timeIntervalSince1970)), forHTTPHeaderField: "Trim-Mtim")
        request.setValue(token, forHTTPHeaderField: "Trim-Token")
        request.setValue(Data(signature).base64EncodedString(), forHTTPHeaderField: "Trim-Sign")
        return request
    }

    static func send(_ request: URLRequest) async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.bytes(for: request)
        try validate(response, request: request)
    }

    static func readRequest(origin: URLComponents, response: [String: Any], token: String) throws -> URLRequest {
        guard let downloads = response["download"] as? [[String: Any]], downloads.count == 1,
              let uri = downloads[0]["uri"] as? String, !uri.isEmpty, let originURL = origin.url,
              let url = URL(string: uri, relativeTo: originURL)?.absoluteURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == origin.scheme, components.host?.lowercased() == origin.host?.lowercased(),
              (components.port ?? defaultPort(components.scheme)) == (origin.port ?? defaultPort(origin.scheme)),
              components.user == nil, components.password == nil, components.fragment == nil,
              components.path.hasPrefix("/"), !components.path.hasPrefix("//") else {
            throw FnOSError.composeUploadRejected
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/text", forHTTPHeaderField: "Content-Type")
        request.setValue("fnos-token=\(token)", forHTTPHeaderField: "Cookie")
        return request
    }

    static func read(_ request: URLRequest, maximumBytes: Int) async throws -> Data {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        try validate(response, request: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw FnOSError.composeUploadRejected }
            data.append(byte)
        }
        return data
    }

    private static func defaultPort(_ scheme: String?) -> Int { scheme == "https" ? 443 : 80 }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 35
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    private static func validate(_ response: URLResponse, request: URLRequest) throws {
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              (200..<300).contains(http.statusCode), http.mimeType?.lowercased() != "text/html" else {
            throw FnOSError.composeUploadRejected
        }
    }

    static func confirmFile(_ response: [String: Any], path: String) throws {
        guard let payload = response["rsp"] as? [String: Any],
              let name = payload["configFiles"] as? String ?? payload["ConfigFiles"] as? String,
              name == filename || matchPath(name, path) else { throw FnOSError.composeUploadRejected }
    }

    static func verifyProject(_ response: [String: Any], name: String, file: String) throws -> FnOSProject {
        let projects = try FnOSClient.decodeProjects(response).filter { $0.name == name }
        guard projects.count == 1, let project = projects.first, let configFile = project.configFile,
              matchPath(configFile, file) else { throw FnOSError.composeDeploymentUnconfirmed }
        return project
    }

    private static func matchPath(_ value: String, _ absolutePath: String) -> Bool {
        value == absolutePath || "/" + value == absolutePath
    }
}
