import Foundation
import Testing
import QCCore
@testable import SynologyKit

private actor MockDSM {
    var replies: [(Int, String)]
    var requests: [URLRequest] = []
    init(_ replies: [(Int, String)]) { self.replies = replies }
    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let (status, body) = replies.removeFirst()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private let discovery = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Container":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#
private let loginSuccess = #"{"success":true,"data":{"sid":"test-session","synotoken":"test-csrf"}}"#
private let endpoint = URL(string: "https://nas.example:5001")!

private func makeClient(_ mock: MockDSM) -> SynologyClient {
    SynologyClient(endpoint: endpoint, transport: { try await mock.send($0) })
}

@Test func sendsCSRFHeaderForEveryAuthenticatedRequest() async throws {
    let replies = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
        (200, #"{"success":true,"data":{"containers":[]}}"#),
        (200, #"{"success":true}"#), (200, #"{"success":true}"#)])
    let client = SynologyClient(endpoint: endpoint, transport: { request in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("_sid=") && request.value(forHTTPHeaderField: "X-SYNO-TOKEN") != "test-csrf" {
            return (Data(#"{"success":false,"error":{"code":119}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        return try await replies.send(request)
    })
    try await client.login(username: "user", password: "pass")
    _ = try await client.containers()
    try await client.perform(.restart, on: ManagedContainer(id: "c1", name: "test", image: "alpine", state: "running"))
    try await client.logout()
    let requests = await replies.requests
    #expect(requests.count == 6)
    for request in requests.prefix(2) { #expect(request.value(forHTTPHeaderField: "X-SYNO-TOKEN") == nil) }
    for request in requests.dropFirst(2) { #expect(request.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf") }
    #expect(requests.allSatisfy { $0.url?.query == nil })
    #expect(requests.allSatisfy { !String(decoding: $0.httpBody ?? Data(), as: UTF8.self).contains("SynoToken=") })
}

@Test(arguments: [106, 107, 119, 150])
func sessionFailureIncludesStageAndCodeWithoutSecrets(code: Int) async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess),
                        (200, "{\"success\":false,\"error\":{\"code\":\(code)}}")])
    let client = makeClient(mock)
    let expected = SynologyError.sessionRejected(code: code, api: "SYNO.API.Info", method: "query")
    await #expect(throws: expected) { try await client.login(username: "private-user", password: "private-password") }
    #expect(expected.localizedDescription.contains("DSM \(code)"))
    #expect(expected.localizedDescription.contains("SYNO.API.Info.query"))
    for secret in ["test-session", "test-csrf", "private-user", "private-password"] {
        #expect(!expected.localizedDescription.contains(secret))
    }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.containers() }
    #expect(await mock.requests.count == 3)
}

@Test func discoversAPIsAndKeepsCredentialsOutOfURLs() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
                        (200, #"{"success":true,"data":{"containers":[{"id":"c1","name":"test","image":"alpine:3","status":"running"}]}}"#)])
    let client = makeClient(mock)
    try await client.login(username: "a+b", password: "p&= +中文", otp: "123456")
    let containers = try await client.containers()
    #expect(containers == [ManagedContainer(id: "c1", name: "test", image: "alpine:3", state: "running")])
    let requests = await mock.requests
    #expect(requests.count == 4)
    #expect(requests.allSatisfy { $0.httpMethod == "POST" && $0.url?.query == nil })
    #expect(requests[1].url?.path == "/webapi/auth.cgi")
    let body = String(decoding: requests[1].httpBody!, as: UTF8.self)
    #expect(body.contains("account=a%2Bb"))
    #expect(body.contains("passwd=p%26%3D%20%2B%E4%B8%AD%E6%96%87"))
    #expect(body.contains("otp_code=123456"))
    #expect(String(decoding: requests[3].httpBody!, as: UTF8.self).contains("_sid=test-session"))
}

@Test func rejectsHTTP200BusinessFailureWithoutRetryingWrite() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
                        (200, #"{"success":false,"error":{"code":105}}"#)])
    let client = makeClient(mock)
    try await client.login(username: "user", password: "pass")
    let target = ManagedContainer(id: "1", name: "test", image: "alpine", state: "running")
    await #expect(throws: SynologyError.apiFailure(105)) { try await client.perform(.stop, on: target) }
    #expect(await mock.requests.count == 4)
}

@Test func expiresSessionAndRequiresExplicitLogin() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
                        (200, #"{"success":false,"error":{"code":106}}"#)])
    let client = makeClient(mock)
    try await client.login(username: "user", password: "pass")
    await #expect(throws: SynologyError.sessionRejected(code: 106, api: "SYNO.Docker.Container", method: "list")) { try await client.containers() }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.containers() }
    #expect(await mock.requests.count == 4)
}

// OTP codes are defined in the official DSM Login Web API Guide, page 18.
@Test(arguments: [403, 406]) func requestsOTPWithoutRetainingPartialSession(code: Int) async throws {
    let mock = MockDSM([(200, discovery), (200, "{\"success\":false,\"error\":{\"code\":\(code)}}")])
    let client = makeClient(mock)
    await #expect(throws: SynologyError.otpRequired) { try await client.login(username: "user", password: "pass") }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.containers() }
}

@Test func rejectsServerProvidedForeignCredentialDestination() async throws {
    let malicious = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"https://other.example/auth.cgi","minVersion":1,"maxVersion":7}}}"#
    let mock = MockDSM([(200, malicious)])
    let client = makeClient(mock)
    await #expect(throws: SynologyError.malformedResponse) { try await client.login(username: "user", password: "pass") }
    #expect(await mock.requests.count == 1)
}

@Test func refusesPlainHTTPByDefaultAndMissingAPI() async throws {
    let mock = MockDSM([(200, #"{"success":true,"data":{}}"#)])
    let plain = SynologyClient(endpoint: URL(string: "http://nas.example:5000")!, transport: { try await mock.send($0) })
    await #expect(throws: SynologyError.insecureTransport) { try await plain.login(username: "u", password: "p") }
    #expect(await mock.requests.isEmpty)
    let secure = makeClient(mock)
    await #expect(throws: SynologyError.apiUnavailable("SYNO.API.Auth")) { try await secure.login(username: "u", password: "p") }
}

@Test func logoutClearsLocalSessionEvenWhenServerFails() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery), (503, "unavailable")])
    let client = makeClient(mock)
    try await client.login(username: "user", password: "pass")
    await #expect(throws: SynologyError.httpStatus(503)) { try await client.logout() }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.containers() }
}

@Test func invalidJSONDoesNotBecomeEmptySuccessfulList() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery), (200, "<html>Login</html>")])
    let client = makeClient(mock)
    try await client.login(username: "user", password: "pass")
    await #expect(throws: SynologyError.malformedResponse) { try await client.containers() }
}

@Test func redirectIsRejected() async {
    let request = URLRequest(url: URL(string: "https://foreign.example")!)
    let response = HTTPURLResponse(url: endpoint, statusCode: 302, httpVersion: nil, headerFields: nil)!
    let session = URLSession(configuration: .ephemeral)
    let task = session.dataTask(with: endpoint)
    await withCheckedContinuation { continuation in
        NoRedirectDelegate().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { followed in
            #expect(followed == nil)
            continuation.resume()
        }
    }
    session.invalidateAndCancel()
}

@Test(arguments: ["https://nas.example:0", "https://nas.example:65536",
                  "https://nas.example/dsm", "https://nas.example/?x=1",
                  "https://user:pass@nas.example", "https://nas.example/#fragment"])
func rejectsInvalidEndpointBeforeNetwork(address: String) async {
    let mock = MockDSM([])
    let client = SynologyClient(endpoint: URL(string: address)!, transport: { try await mock.send($0) })
    await #expect(throws: SynologyError.invalidEndpoint) { try await client.login(username: "u", password: "p") }
    #expect(await mock.requests.isEmpty)
}

@Test(arguments: ["HTTPS://nas.example:5001/", "https://nas.example"])
func acceptsCaseInsensitiveSchemeAndRootPath(address: String) async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery)])
    let client = SynologyClient(endpoint: URL(string: address)!, transport: { try await mock.send($0) })
    try await client.login(username: "u", password: "p")
    #expect(await mock.requests.count == 3)
}

// Shapes follow Synology Login Guide pp. 13–14 and MIT ryantenney/synodock's
// client.go (Containers/ContainerAction/Container), not a response captured from our NAS.
@Test func honorsJSONParametersAndMixedDSMFields() async throws {
    let jsonDiscovery = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"entry.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Container":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"}}}"#
    let mock = MockDSM([(200, jsonDiscovery), (200, loginSuccess), (200, jsonDiscovery),
                        (200, #"{"success":true,"data":{"containers":[{"name":"web","Name":"/web","id":"c1","Id":"docker-id","status":"running","Status":"Up 3 hours","Image":"nginx:1"}]}}"#),
                        (200, #"{"success":true}"#)])
    let client = makeClient(mock)
    try await client.login(username: "u", password: "p")
    let containers = try await client.containers()
    let container = try #require(containers.first)
    #expect(container.id == "c1")
    #expect(container.name == "web")
    #expect(container.image == "nginx:1")
    #expect(container.state == "running")
    try await client.perform(.restart, on: container)
    let requests = await mock.requests
    let listBody = String(decoding: requests[3].httpBody!, as: UTF8.self)
    #expect(listBody.contains("type=%22all%22"))
    #expect(listBody.contains("limit=-1"))
    #expect(listBody.contains("offset=0"))
    let actionBody = String(decoding: requests[4].httpBody!, as: UTF8.self)
    #expect(actionBody.contains("name=%22web%22"))
    #expect(actionBody.contains("method=restart"))
    #expect(actionBody.contains("_sid=test-session"))
}

@Test func reloginEndsPreviousSession() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery), (200, #"{"success":true}"#),
                        (200, discovery), (200, loginSuccess), (200, discovery)])
    let client = makeClient(mock)
    try await client.login(username: "u", password: "p")
    try await client.login(username: "another", password: "p")
    let requests = await mock.requests
    #expect(requests.count == 7)
    let logoutBody = String(decoding: requests[3].httpBody!, as: UTF8.self)
    #expect(logoutBody.contains("method=logout"))
    #expect(logoutBody.contains("_sid=test-session"))
}

@Test func failedPostLoginDiscoveryEndsSession() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (502, "unavailable"), (200, #"{"success":true}"#)])
    let client = makeClient(mock)
    await #expect(throws: SynologyError.httpStatus(502)) { try await client.login(username: "u", password: "p") }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.containers() }
    let requests = await mock.requests
    #expect(requests.count == 4)
    #expect(String(decoding: requests[3].httpBody!, as: UTF8.self).contains("method=logout"))
}

private actor SuspendedDiscovery {
    private var pending: CheckedContinuation<Void, Never>?
    private var observed: CheckedContinuation<Void, Never>?
    func waitForRequest() async {
        if pending != nil { return }
        await withCheckedContinuation { observed = $0 }
    }
    func release() { pending?.resume(); pending = nil }
    func send(_ request: URLRequest) async -> (Data, HTTPURLResponse) {
        await withCheckedContinuation { continuation in
            pending = continuation
            observed?.resume()
            observed = nil
        }
        return (Data(#"{"success":true,"data":{}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@Test func concurrentSessionMutationIsRejected() async throws {
    let server = SuspendedDiscovery()
    let client = SynologyClient(endpoint: endpoint, transport: { await server.send($0) })
    let login = Task { try await client.login(username: "u", password: "p") }
    await server.waitForRequest()
    await #expect(throws: SynologyError.operationInProgress) { try await client.logout() }
    await #expect(throws: SynologyError.operationInProgress) { try await client.login(username: "v", password: "p") }
    await #expect(throws: SynologyError.operationInProgress) { try await client.logs(containerName: "test") }
    await #expect(throws: SynologyError.operationInProgress) { try await client.projects() }
    await #expect(throws: SynologyError.operationInProgress) { try await client.images() }
    await #expect(throws: SynologyError.operationInProgress) { try await client.startImagePull(repository: "alpine") }
    await #expect(throws: SynologyError.operationInProgress) { try await client.imagePullStatus(taskID: "t1") }
    await server.release()
    await #expect(throws: SynologyError.apiUnavailable("SYNO.API.Auth")) { try await login.value }
    try await client.logout()
}

@Test func allowsExplicitHTTPAndUsesNameWhenIDIsAbsent() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
                        (200, #"{"success":true,"data":{"containers":[{"name":"test","image":"alpine:3","status":"stopped"}]}}"#)])
    let client = SynologyClient(endpoint: URL(string: "http://nas.example:5000")!, allowInsecureHTTP: true,
                                transport: { try await mock.send($0) })
    try await client.login(username: "u", password: "p")
    let result = try await client.containers()
    #expect(result.first?.id == "test")
    #expect(result.first?.state == "stopped")
}

@Test func readsDockerStartTimeWithoutExposingOtherRuntimeFields() async throws {
    let mock = MockDSM([(200, discovery), (200, loginSuccess), (200, discovery),
        (200, #"{"success":true,"data":{"containers":[{"id":"c1","name":"qcdocker-probe","image":"busybox:1.36.1","status":"running","State":{"StartedAt":"2026-11-13T12:00:01.123456789Z","Running":true},"Env":["SECRET=private"]}]}}"#)])
    let client = makeClient(mock)
    try await client.login(username: "u", password: "p")
    let result = try await client.containers()
    #expect(result.first?.startedAt == "2026-11-13T12:00:01.123456789Z")
    #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("SECRET"))
}
