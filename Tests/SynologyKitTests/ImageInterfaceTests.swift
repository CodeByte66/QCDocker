import Foundation
import Testing
@testable import SynologyKit

private let imageEndpoint = URL(string: "https://nas.example:5001")!
private let imageDiscovery = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Image":{"path":"image.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"}}}"#

private actor ImageDSM {
    enum Reply: Sendable {
        case response(Int, String)
        case lostConnection
    }
    var replies: [Reply]
    var requests: [URLRequest] = []

    init(_ replies: [Reply], discovery: String = imageDiscovery) {
        self.replies = [.response(200, discovery), .response(200, #"{"success":true,"data":{"sid":"test-session","synotoken":"test-csrf"}}"#), .response(200, discovery)] + replies
    }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        switch replies.removeFirst() {
        case let .response(status, body):
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        case .lostConnection: throw URLError(.networkConnectionLost)
        }
    }

    func client() -> SynologyClient {
        SynologyClient(endpoint: imageEndpoint, transport: { try await self.send($0) })
    }
}

private func imageForm(_ request: URLRequest) -> [String: String] {
    Dictionary(uniqueKeysWithValues: String(decoding: request.httpBody ?? Data(), as: UTF8.self).split(separator: "&").map {
        let pair = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(pair[0]).removingPercentEncoding!, String(pair[1]).removingPercentEncoding!)
    })
}

@Test func imageListUsesDiscoveredEndpointAndTypedJSONParameters() async throws {
    let mock = ImageDSM([.response(200, #"{"success":true,"data":{"images":[{"id":"sha256:b","repository":"z/example","tags":["latest","v1"],"size":50509416,"created":1745034718},{"id":"sha256:a","repository":"<none>","tags":["<none>"]}]}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let result = try await client.images()
    #expect(result == [SynologyImage(id: "sha256:a", repository: "<none>", tags: ["<none>"]), SynologyImage(id: "sha256:b", repository: "z/example", tags: ["latest", "v1"], size: 50509416, created: 1745034718)])
    #expect(try JSONDecoder().decode([SynologyImage].self, from: JSONEncoder().encode(result)) == result)
    let requests = await mock.requests
    let request = try #require(requests.last)
    #expect(request.url?.path == "/webapi/image.cgi")
    #expect(request.url?.query == nil)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf")
    #expect(imageForm(request) == ["api": "SYNO.Docker.Image", "version": "1", "method": "list", "limit": "-1", "offset": "0", "show_dsm": "false", "_sid": "test-session"])
    #expect(imageForm(requests[2])["query"]?.contains("SYNO.Docker.Image") == true)
}

@Test func imagePullSubmissionAndEachStatusCheckAreSingleExplicitRequests() async throws {
    let mock = ImageDSM([
        .response(200, #"{"success":true,"data":{"task_id":"task+&1"}}"#),
        .response(200, #"{"success":true,"data":{"finished":false}}"#),
        .response(200, #"{"success":true,"data":{"finished":true}}"#),
        .response(200, #"{"success":true,"data":{"images":[]}}"#)
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let task = try await client.startImagePull(repository: "library/alpine", tag: "3.20")
    #expect(task == SynologyImagePullTask(taskID: "task+&1"))
    #expect(await mock.requests.count == 4)
    #expect(try await client.imagePullStatus(taskID: task.taskID) == .running)
    #expect(try await client.imagePullStatus(taskID: task.taskID) == .finished)
    #expect(try await client.images().isEmpty)
    let requests = await mock.requests
    var submission = imageForm(requests[3])
    let repositoryValue = submission.removeValue(forKey: "repository")
    let repositoryJSON = try #require(repositoryValue)
    #expect(try JSONDecoder().decode(String.self, from: Data(repositoryJSON.utf8)) == "library/alpine")
    #expect(submission == ["api": "SYNO.Docker.Image", "version": "1", "method": "pull_start", "tag": "\"3.20\"", "registry": "\"\"", "username": "\"\"", "password": "\"\"", "_sid": "test-session"])
    #expect(imageForm(requests[4])["task_id"] == "\"task+&1\"")
    #expect(imageForm(requests[5])["method"] == "pull_status")
    #expect(requests.count == 7)
}

@Test(arguments: [#""private daemon error""#, #"{"code":123}"#, "[1]", "true", "1"])
func imageTaskFailureOverridesFinished(errorValue: String) async throws {
    for key in ["error", "errors"] {
        let mock = ImageDSM([.response(200, "{\"success\":true,\"data\":{\"finished\":true,\"\(key)\":\(errorValue)}}")])
        let client = await mock.client()
        try await client.login(username: "u", password: "p")
        let status = try await client.imagePullStatus(taskID: "t1")
        #expect(status == .failed)
        #expect(!String(decoding: try JSONEncoder().encode(status), as: UTF8.self).contains("private"))
    }
}

@Test(arguments: ["null", "false", "0", #""""#, "[]", "{}"])
func emptyImageTaskErrorsDoNotOverrideFinished(errorValue: String) async throws {
    let mock = ImageDSM([.response(200, "{\"success\":true,\"data\":{\"finished\":true,\"error\":\(errorValue),\"errors\":\(errorValue)}}")])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    #expect(try await client.imagePullStatus(taskID: "t1") == .finished)
}

@Test(arguments: [#"{"success":true}"#, #"{"success":true,"data":{}}"#, #"{"success":true,"data":{"finished":"true"}}"#, #"{"success":true,"data":{"finished":1}}"#])
func malformedImageTaskStatusNeverReportsCompletion(payload: String) async throws {
    let mock = ImageDSM([.response(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.malformedResponse) { try await client.imagePullStatus(taskID: "t1") }
}

@Test(arguments: [#"{"success":true}"#, #"{"success":true,"data":{"task_id":""}}"#, #"{"success":true,"data":{"task_id":1}}"#, "<html>gateway error</html>"])
func unrecognizedPullSubmissionIsUncertainAndNeverRetried(payload: String) async throws {
    let mock = ImageDSM([.response(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.imagePullSubmissionUncertain) { try await client.startImagePull(repository: "alpine") }
    #expect(await mock.requests.count == 4)
}

@Test func lostPullResponseAndHTTPFailureNeverReplaySubmission() async throws {
    for reply: ImageDSM.Reply in [.lostConnection, .response(502, "gateway") ] {
        let mock = ImageDSM([reply, .response(200, #"{"success":true,"data":{"images":[]}}"#)])
        let client = await mock.client()
        try await client.login(username: "u", password: "p")
        await #expect(throws: SynologyError.imagePullSubmissionUncertain) { try await client.startImagePull(repository: "alpine") }
        #expect(await mock.requests.count == 4)
        #expect(try await client.images().isEmpty)
    }
}

@Test func pullBusinessFailureAndRejectedSessionRemainExplicit() async throws {
    let mock = ImageDSM([.response(200, #"{"success":false,"error":{"code":105}}"#), .response(200, #"{"success":false,"error":{"code":119}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.apiFailure(105)) { try await client.startImagePull(repository: "alpine") }
    await #expect(throws: SynologyError.sessionRejected(code: 119, api: "SYNO.Docker.Image", method: "pull_status")) { try await client.imagePullStatus(taskID: "t1") }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.images() }
    #expect(await mock.requests.count == 5)
}

@Test(arguments: ["", "Alpine", "alpine:latest", "alpine@sha256:123", "https://hub.docker.com/alpine", "ghcr.io/team/image", "example.com/image", "localhost/image", "a//b", "alpine\n", "alpine ", "../alpine"])
func invalidPullRepositoryIsRejectedBeforeNetwork(repository: String) async throws {
    let mock = ImageDSM([])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.invalidParameter("repository")) { try await client.startImagePull(repository: repository) }
    #expect(await mock.requests.count == 3)
}

@Test(arguments: ["", "latest\n", " latest", "a/b", "x:y", ".latest", "-latest", String(repeating: "a", count: 129)])
func invalidPullTagIsRejectedBeforeNetwork(tag: String) async throws {
    let mock = ImageDSM([])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.invalidParameter("tag")) { try await client.startImagePull(repository: "alpine", tag: tag) }
    #expect(await mock.requests.count == 3)
}

@Test(arguments: [#"{"success":true}"#, #"{"success":true,"data":{"images":null}}"#, #"{"success":true,"data":{"images":[{"id":"x","repository":"alpine","tags":"latest"}]}}"#, #"{"success":true,"data":{"images":[{"id":"x","repository":"alpine","tags":[],"size":-1}]}}"#, #"{"success":true,"data":{"images":[{"id":"x","repository":"alpine","tags":[],"created":"now"}]}}"#])
func malformedImageListIsNotEmptySuccess(payload: String) async throws {
    let mock = ImageDSM([.response(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.malformedResponse) { try await client.images() }
}

@Test func imageCallsHonorDiscoveryAndTaskValidation() async throws {
    let missing = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Image":{"path":"image.cgi","minVersion":2,"maxVersion":2}}}"#
    let mock = ImageDSM([], discovery: missing)
    let client = await mock.client()
    await #expect(throws: SynologyError.notAuthenticated) { try await client.startImagePull(repository: "alpine") }
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.invalidParameter("taskID")) { try await client.imagePullStatus(taskID: " \n") }
    await #expect(throws: SynologyError.apiUnavailable("SYNO.Docker.Image")) { try await client.images() }
    await #expect(throws: SynologyError.apiUnavailable("SYNO.Docker.Image")) { try await client.startImagePull(repository: "alpine") }
    #expect(await mock.requests.count == 3)
}

@Test func imagePullRespectsNonJSONDiscoveryAndAllowsValidTagBoundary() async throws {
    let plainDiscovery = imageDiscovery.replacingOccurrences(of: ",\"requestFormat\":\"JSON\"", with: "")
    let mock = ImageDSM([.response(200, #"{"success":true,"data":{"task_id":"t1"}}"#)], discovery: plainDiscovery)
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let tag = String(repeating: "A", count: 128)
    _ = try await client.startImagePull(repository: "my_org/my.image--test", tag: tag)
    let requests = await mock.requests
    #expect(imageForm(requests[3])["tag"] == tag)
    #expect(imageForm(requests[3])["repository"] == "my_org/my.image--test")
    #expect(imageForm(requests[3])["registry"] == "")
}
