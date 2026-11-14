import Foundation
import QCCore
import Testing
@testable import SynologyKit

private let readOnlyEndpoint = URL(string: "https://nas.example:5001")!
private let readOnlyDiscovery = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Container":{"path":"container.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"},"SYNO.Docker.Container.Log":{"path":"logs.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"},"SYNO.Docker.Project":{"path":"projects.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"}}}"#
private let projectID1 = "00000000-0000-4000-8000-000000000001"
private let projectID2 = "00000000-0000-4000-8000-000000000002"
private let projectID3 = "00000000-0000-4000-8000-000000000003"
private let composeFilesDiscovery = #"{"success":true,"data":{"SYNO.FileStation.List":{"path":"files.cgi","minVersion":2,"maxVersion":2,"requestFormat":"JSON"},"SYNO.FileStation.CreateFolder":{"path":"files.cgi","minVersion":2,"maxVersion":2,"requestFormat":"JSON"}}}"#
private let composeFixtureName = "qcdocker-compose-test"
private let composeFixtureYAML = "services:\n  probe:\n    image: busybox:1.36.1\n    command: [sleep, '60']\n"

private let composePreparation = [
    (200, composeFilesDiscovery),
    (200, #"{"success":true,"data":{}}"#),
    (200, #"{"success":true,"data":{"total":0,"offset":0,"files":[]}}"#),
    (200, #"{"success":false,"error":{"code":408}}"#)
]
private let composeCreation = [
    (200, #"{"success":true,"data":{"folders":[{"path":"/docker/qcdocker-compose-test","isdir":true}]}}"#),
    (200, #"{"success":true,"data":{"total":0,"offset":0,"files":[]}}"#),
    (200, #"{"success":true,"data":{"name":"qcdocker-compose-test","id":"\#(projectID1)"}}"#)
]

private actor ReadOnlyDSM {
    var replies: [(Int, String)]
    var requests: [URLRequest] = []

    init(_ payloads: [(Int, String)] = [], discovery: String = readOnlyDiscovery) {
        replies = [(200, discovery), (200, #"{"success":true,"data":{"sid":"test-session","synotoken":"test-csrf"}}"#), (200, discovery)] + payloads
    }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let (status, body) = replies.removeFirst()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func client() -> SynologyClient {
        SynologyClient(endpoint: readOnlyEndpoint, transport: { try await self.send($0) })
    }
}

private func formFields(_ request: URLRequest) -> [String: String] {
    let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    return Dictionary(uniqueKeysWithValues: body.split(separator: "&").map {
        let pair = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(pair[0]).removingPercentEncoding!, String(pair[1]).removingPercentEncoding!)
    })
}

private func fixtureProject(status: String, ids: [String] = ["c1", "c2"]) -> String {
    let memberIDs = ids.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"success":true,"data":{"\#(projectID1)":{"id":"\#(projectID1)","name":"stack","status":"\#(status)","containerIds":[\#(memberIDs)]},"\#(projectID2)":{"id":"\#(projectID2)","name":"stack","status":"RUNNING","containerIds":["other"]}}}"#
}

private func fixtureContainers(status: String) -> String {
    #"{"success":true,"data":{"containers":[{"id":"c1","name":"web","status":"\#(status)","image":"busybox:1.36.1"},{"id":"c2","name":"worker","status":"\#(status)","image":"busybox:1.36.1"},{"id":"other","name":"outside","status":"running","image":"busybox:1.36.1"}]}}"#
}

@Test func synologyProjectMembersUseExactProjectAndContainerIDs() async throws {
    let mock = ReadOnlyDSM([(200, fixtureProject(status: "RUNNING")), (200, fixtureContainers(status: "running"))])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let members = try await client.projectContainers(id: projectID1, name: "stack")
    #expect(members.map(\.id) == ["c1", "c2"])
    #expect(members.map(\.name) == ["web", "worker"])
    #expect(await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] } == ["list", "list"])
}

@Test(arguments: [ComposeProjectAction.start, ComposeProjectAction.stop])
func synologyProjectActionTargetsExactIDAndConfirmsAllMembers(action: ComposeProjectAction) async throws {
    let before = action == .start ? "stopped" : "running"
    let after = action == .start ? "running" : "exited"
    let mock = ReadOnlyDSM([
        (200, fixtureProject(status: before.uppercased())), (200, fixtureContainers(status: before)),
        (200, "data: \"Exit Code: 0\"\n"),
        (200, fixtureProject(status: action == .start ? "RUNNING" : "STOPPED")),
        (200, fixtureContainers(status: after))
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    try await client.performProject(action, id: projectID1, name: "stack")
    let requests = await mock.requests.dropFirst(3)
    #expect(requests.map(formFields).compactMap { $0["method"] } == ["list", "list", action.rawValue + "_stream", "list", "list"])
    let mutation = try #require(requests.dropFirst(2).first)
    #expect(formFields(mutation)["id"] == "\"\(projectID1)\"")
    #expect(mutation.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf")
}

@Test func synologyProjectActionDoesNotReplayAfterAmbiguousAcknowledgement() async throws {
    let mock = ReadOnlyDSM([
        (200, fixtureProject(status: "RUNNING")), (200, fixtureContainers(status: "running")),
        (200, "<html>proxy error</html>"),
        (200, fixtureProject(status: "STOPPED")), (200, fixtureContainers(status: "exited"))
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    try await client.performProject(.stop, id: projectID1, name: "stack")
    #expect(await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] } == ["list", "list", "stop_stream", "list", "list"])
}

@Test func synologyProjectActionRefusesMissingMembersOrChangedProject() async throws {
    let mock = ReadOnlyDSM([
        (200, fixtureProject(status: "RUNNING")),
        (200, fixtureProject(status: "RUNNING", ids: ["c1", "missing"])),
        (200, fixtureContainers(status: "running"))
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeProjectChanged) {
        try await client.performProject(.stop, id: projectID1, name: "renamed")
    }
    await #expect(throws: SynologyError.composeMembersUnavailable) {
        try await client.performProject(.stop, id: projectID1, name: "stack")
    }
    #expect(await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] } == ["list", "list", "list"])
}

@Test func synologyProjectActionDoesNotAcceptChangedMembership() async throws {
    let mock = ReadOnlyDSM([
        (200, fixtureProject(status: "RUNNING")), (200, fixtureContainers(status: "running")),
        (200, "data: \"Exit Code: 0\"\n"),
        (200, fixtureProject(status: "STOPPED", ids: ["c1", "other"]))
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeProjectChanged) {
        try await client.performProject(.stop, id: projectID1, name: "stack")
    }
    #expect(await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] } == ["list", "list", "stop_stream", "list"])
}

@Test func synologyComposeCreatesAndStartsOnlyItsOwnProjectThenVerifiesRunningContainers() async throws {
    let mock = ReadOnlyDSM(composePreparation + composeCreation + [
        (200, "data: \"Started probe\\nExit Code: 0\"\n"),
        (200, #"{"success":true,"data":{"\#(projectID1)":{"id":"\#(projectID1)","name":"qcdocker-compose-test","status":"RUNNING","containerIds":["new-container"]}}}"#),
        (200, #"{"success":true,"data":{"containers":[{"id":"new-container","name":"project-probe","status":"running","image":"busybox:1.36.1"}]}}"#)
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    try await client.deployCompose(name: composeFixtureName, directory: "/docker", yaml: composeFixtureYAML)
    let calls = await mock.requests.dropFirst(3)
    let fields = calls.map(formFields)
    #expect(fields.compactMap { $0["method"] } == ["query", "list", "list", "list", "create", "list", "create", "build_stream", "list", "list"])
    #expect(fields[4]["folder_path"] == #"["\/docker"]"#)
    #expect(fields[4]["force_parent"] == "false")
    #expect(fields[6]["enable_service_portal"] == "false")
    let quoted = try #require(fields[6]["content"])
    #expect(try JSONDecoder().decode(String.self, from: Data(quoted.utf8)) == composeFixtureYAML)
    #expect(fields[7]["id"] == "\"\(projectID1)\"")
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf" })
}

@Test func synologyComposeRefusesExistingChildWithoutSendingMutation() async throws {
    let replies = composePreparation.dropLast() + [(200, #"{"success":true,"data":{"total":0,"offset":0,"files":[]}}"#)]
    let mock = ReadOnlyDSM(Array(replies))
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeConflict) {
        try await client.deployCompose(name: composeFixtureName, directory: "/docker", yaml: composeFixtureYAML)
    }
    let methods = await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] }
    #expect(methods == ["query", "list", "list", "list"])
}

@Test func synologyComposeRejectsMismatchedCreateReplyAndDoesNotStart() async throws {
    let mock = ReadOnlyDSM(composePreparation + composeCreation.dropLast() + [
        (200, #"{"success":true,"data":{"name":"different-project","id":"\#(projectID1)"}}"#)
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeCreationUncertain) {
        try await client.deployCompose(name: composeFixtureName, directory: "/docker", yaml: composeFixtureYAML)
    }
    let methods = await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] }
    #expect(methods == ["query", "list", "list", "list", "create", "list", "create"])
}

@Test func synologyComposeCannotStartAnExistingProjectWithAnotherName() async throws {
    var preparation = composePreparation
    preparation[1] = (200, #"{"success":true,"data":{"\#(projectID1)":{"id":"\#(projectID1)","name":"unrelated","status":"STOPPED"}}}"#)
    let mock = ReadOnlyDSM(preparation + composeCreation)
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeCreationUncertain) {
        try await client.deployCompose(name: composeFixtureName, directory: "/docker", yaml: composeFixtureYAML)
    }
    let methods = await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] }
    #expect(methods == ["query", "list", "list", "list", "create", "list", "create"])
}

@Test(arguments: ["<html>gateway error</html>", "data: \"Build requested\"", "Exit Code: 1\nExit Code: 0\n"])
func synologyComposeUnconfirmedStreamNeverRetriesOrReportsRunning(body: String) async throws {
    let mock = ReadOnlyDSM(composePreparation + composeCreation + [(200, body)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.composeStartUncertain) {
        try await client.deployCompose(name: composeFixtureName, directory: "/docker", yaml: composeFixtureYAML)
    }
    let methods = await mock.requests.dropFirst(3).map(formFields).compactMap { $0["method"] }
    #expect(methods == ["query", "list", "list", "list", "create", "list", "create", "build_stream"])
}

@Test func readOnlyRequestsUseDiscoveryJSONEncodingAndCSRF() async throws {
    let mock = ReadOnlyDSM([
        (200, #"{"success":true,"data":{"logs":[{"created":"2025-06-15T10:38:55.869358659Z","stream":"future-stream","text":"a\n中文","docid":"1"}],"total":1}}"#),
        (200, #"{"success":true,"data":{}}"#)
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let name = "test&+中文\""
    let page = try await client.logs(containerName: name, offset: 7, limit: 500)
    #expect(page == ContainerLogPage(logs: [ContainerLogEntry(created: "2025-06-15T10:38:55.869358659Z", stream: "future-stream", text: "a\n中文", docid: "1")], total: 1))
    #expect(try await client.projects().isEmpty)
    let requests = await mock.requests
    #expect(requests.count == 5)
    #expect(formFields(requests[2])["query"]?.contains("SYNO.Docker.Container.Log,SYNO.Docker.Project") == true)
    #expect(requests[3].url?.path == "/webapi/logs.cgi")
    let log = formFields(requests[3])
    #expect(log["name"] == String(decoding: try JSONEncoder().encode(name), as: UTF8.self))
    #expect(log["offset"] == "7")
    #expect(log["limit"] == "500")
    #expect(log["sort_dir"] == "\"DESC\"")
    #expect(log["keyword"] == "\"\"")
    #expect(log["version"] == "1")
    #expect(log["method"] == "get")
    #expect(requests[4].url?.path == "/webapi/projects.cgi")
    #expect(formFields(requests[4]) == ["api": "SYNO.Docker.Project", "method": "list", "version": "1", "_sid": "test-session"])
    for request in requests.dropFirst(2) {
        #expect(request.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf")
        #expect(request.httpMethod == "POST")
        #expect(request.url?.query == nil)
    }
}

@Test func logsPreserveRawTimeAndAllowAbsentOptionalID() async throws {
    let mock = ReadOnlyDSM([(200, #"{"success":true,"data":{"logs":[{"created":"unparsed-time","stream":"stdout","text":""}],"total":1}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let page = try await client.logs(containerName: "test")
    #expect(page.logs == [ContainerLogEntry(created: "unparsed-time", stream: "stdout", text: "")])
    #expect(try JSONDecoder().decode(ContainerLogPage.self, from: JSONEncoder().encode(page)) == page)
    let requests = await mock.requests
    #expect(formFields(requests[3])["offset"] == "0")
    #expect(formFields(requests[3])["limit"] == "100")
}

@Test func readOnlyEmptyResponsesAreSuccessful() async throws {
    let mock = ReadOnlyDSM([(200, #"{"success":true,"data":{"logs":[],"total":0}}"#), (200, #"{"success":true,"data":{}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    #expect(try await client.logs(containerName: "test", limit: 1) == ContainerLogPage(logs: [], total: 0))
    #expect(try await client.projects() == [])
}

@Test func projectDictionaryIsSortedAndPreservesUnknownStatusAndOptionalCounts() async throws {
    let payload = """
    {"success":true,"data":{
      "\(projectID2)":{"id":"\(projectID2)","name":"same","status":"FUTURE_STATE","containerIds":[],"services":[{"private":"ignored"}],"content":"SECRET"},
      "\(projectID1)":{"id":"\(projectID1)","name":"same","status":"STOPPED"},
      "\(projectID3)":{"id":"\(projectID3)","name":"alpha","status":"RUNNING","containerIds":["c1","c2"]}
    }}
    """
    let mock = ReadOnlyDSM([(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let projects = try await client.projects()
    #expect(projects == [SynologyProject(id: projectID3, name: "alpha", status: "RUNNING", containerIds: ["c1", "c2"]), SynologyProject(id: projectID1, name: "same", status: "STOPPED"), SynologyProject(id: projectID2, name: "same", status: "FUTURE_STATE", containerIds: [])])
    let encoded = try JSONEncoder().encode(projects)
    #expect(!String(decoding: encoded, as: UTF8.self).contains("SECRET"))
    #expect(try JSONDecoder().decode([SynologyProject].self, from: encoded) == projects)
    #expect(await mock.requests.count == 4)
}

@Test(arguments: [
    #"{"success":true}"#,
    #"{"success":true,"data":null}"#,
    #"{"success":true,"data":{"total":0}}"#,
    #"{"success":true,"data":{"logs":[],"total":"0"}}"#,
    #"{"success":true,"data":{"logs":[],"total":-1}}"#,
    #"{"success":true,"data":{"logs":[{"created":123,"stream":"stdout","text":"x"}],"total":1}}"#,
    #"{"success":true,"data":{"logs":[{"created":"x","stream":"stdout","text":"x","docid":1}],"total":1}}"#,
    #"{"success":true,"data":{"logs":[{"created":"x","text":"x"}],"total":1}}"#
])
func malformedLogResponsesAreNotEmptySuccess(payload: String) async throws {
    let mock = ReadOnlyDSM([(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.malformedResponse) { try await client.logs(containerName: "test") }
}

@Test(arguments: [
    #"{"success":true}"#,
    #"{"success":true,"data":[]}"#,
    #"{"success":true,"data":{"projects":[]}}"#,
    #"{"success":true,"data":{"not-uuid":{"id":"not-uuid","name":"test","status":"STOPPED"}}}"#,
    #"{"success":true,"data":{"00000000-0000-4000-8000-000000000001":{"id":"00000000-0000-4000-8000-000000000002","name":"test","status":"STOPPED"}}}"#,
    #"{"success":true,"data":{"00000000-0000-4000-8000-000000000001":{"id":"00000000-0000-4000-8000-000000000001","name":"test","status":1}}}"#,
    #"{"success":true,"data":{"00000000-0000-4000-8000-000000000001":{"id":"00000000-0000-4000-8000-000000000001","name":"test","status":"STOPPED","containerIds":[1]}}}"#
])
func malformedProjectResponsesAreNotEmptySuccess(payload: String) async throws {
    let mock = ReadOnlyDSM([(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.malformedResponse) { try await client.projects() }
}

@Test func invalidLogParametersFailBeforeNetworkAndReleaseOperationLock() async throws {
    let mock = ReadOnlyDSM([(200, #"{"success":true,"data":{}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    for name in ["", " \n"] {
        await #expect(throws: SynologyError.invalidParameter("containerName")) { try await client.logs(containerName: name) }
    }
    await #expect(throws: SynologyError.invalidParameter("offset")) { try await client.logs(containerName: "test", offset: -1) }
    for limit in [0, -1, 501, Int.max] {
        await #expect(throws: SynologyError.invalidParameter("limit")) { try await client.logs(containerName: "test", limit: limit) }
    }
    #expect(await mock.requests.count == 3)
    #expect(try await client.projects().isEmpty)
}

@Test func readOnlyFailuresKeepBusinessErrorsAndExpireRejectedSessions() async throws {
    let mock = ReadOnlyDSM([(200, #"{"success":false,"error":{"code":105}}"#), (503, "unavailable"), (200, #"{"success":false,"error":{"code":119}}"#)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.apiFailure(105)) { try await client.logs(containerName: "test") }
    await #expect(throws: SynologyError.httpStatus(503)) { try await client.projects() }
    await #expect(throws: SynologyError.sessionRejected(code: 119, api: "SYNO.Docker.Project", method: "list")) { try await client.projects() }
    await #expect(throws: SynologyError.notAuthenticated) { try await client.logs(containerName: "test") }
    #expect(await mock.requests.count == 6)
}

@Test func readOnlyAPIsRequireSupportedDiscoveryVersions() async throws {
    let discovery = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Container.Log":{"path":"entry.cgi","minVersion":2,"maxVersion":2}}}"#
    let mock = ReadOnlyDSM(discovery: discovery)
    let client = await mock.client()
    await #expect(throws: SynologyError.notAuthenticated) { try await client.projects() }
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.apiUnavailable("SYNO.Docker.Container.Log")) { try await client.logs(containerName: "test") }
    await #expect(throws: SynologyError.apiUnavailable("SYNO.Docker.Project")) { try await client.projects() }
    #expect(await mock.requests.count == 3)
}

@Test func logsRespectDiscoveryWithoutJSONParameterFormat() async throws {
    let discovery = readOnlyDiscovery.replacingOccurrences(of: ",\"requestFormat\":\"JSON\"", with: "")
    let mock = ReadOnlyDSM([(200, #"{"success":true,"data":{"logs":[],"total":0}}"#)], discovery: discovery)
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    _ = try await client.logs(containerName: "test&+中文")
    let requests = await mock.requests
    #expect(formFields(requests[3])["name"] == "test&+中文")
    #expect(formFields(requests[3])["sort_dir"] == "DESC")
    #expect(formFields(requests[3])["keyword"] == "")
}

@Test func configurationUsesDiscoveredContainerGetAndDecodesStoppedContainerBindings() async throws {
    let payload = #"""
    {"success":true,"data":{"details":{"Name":"/web","HostConfig":{"PortBindings":{
      "80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"},{"HostIp":"::1","HostPort":"8081"}],
      "53/udp":[{"HostIp":"","HostPort":""}]}},"NetworkSettings":{"Ports":{}},
      "Mounts":[{"Type":"bind","Source":"/volume1/share/config","Destination":"/app/config","RW":false},
                {"Type":"bind","Source":"/volume1/share/data","Destination":"/data","Mode":"rw,rprivate"},
                {"Type":"volume","Source":"/docker/volume","Destination":"/volume"},
                {"Type":"tmpfs","Source":"","Destination":"/run"}],
      "Config":{"Env":["SECRET=DO_NOT_EXPOSE"]}},"profile":{"env_variables":[{"key":"SECRET","value":"DO_NOT_EXPOSE"}]}}}
    """#
    let mock = ReadOnlyDSM([(200, payload)])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    let config = try await client.configuration(containerName: "web")
    #expect(config.ports == [ContainerPortMapping(containerPort: "53", transport: "udp"),
                             ContainerPortMapping(containerPort: "80", hostPort: "8080", hostAddress: "127.0.0.1", transport: "tcp"),
                             ContainerPortMapping(containerPort: "80", hostPort: "8081", hostAddress: "::1", transport: "tcp")])
    #expect(config.mounts == [ContainerMount(source: "/volume1/share/config", destination: "/app/config", readOnly: true),
                              ContainerMount(source: "/volume1/share/data", destination: "/data", readOnly: false)])
    let requests = await mock.requests
    #expect(requests.count == 4)
    #expect(requests.last?.url?.path == "/webapi/container.cgi")
    #expect(requests.last?.url?.query == nil)
    #expect(requests.last?.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "test-csrf")
    let request = try #require(requests.last)
    #expect(formFields(request) == ["api": "SYNO.Docker.Container", "method": "get", "version": "1",
                                    "name": "\"web\"", "_sid": "test-session"])
}

@Test func configurationDistinguishesUnreportedFieldsFromEmptyAndDecodesAlternateDetails() async throws {
    let mock = ReadOnlyDSM([
        (200, #"{"success":true,"data":{"details":{"Name":"web","Mounts":[]}}}"#),
        (200, #"{"success":true,"data":{"name":"web","ports":[{"private_port":90,"public_port":9090,"type":"tcp"}],"volumes":[{"host_volume_path":"/data","mount_point":"/target","mode":"ro"}]}}"#),
        (200, #"{"success":true,"data":{"details":{"Name":"web","NetworkSettings":{"Ports":{"81/tcp":null}}}}}"#),
    ])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    #expect(try await client.configuration(containerName: "web") == ManagedContainerConfiguration(ports: nil, mounts: []))
    #expect(try await client.configuration(containerName: "web") == ManagedContainerConfiguration(
        ports: [ContainerPortMapping(containerPort: "90", hostPort: "9090", transport: "tcp")],
        mounts: [ContainerMount(source: "/data", destination: "/target", readOnly: true)]))
    #expect(try await client.configuration(containerName: "web") == ManagedContainerConfiguration(
        ports: [ContainerPortMapping(containerPort: "81", transport: "tcp")], mounts: nil))
}

@Test(arguments: [
    #"{"details":[]}"#,
    #"{"details":{"Name":"/other"}}"#,
    #"{"details":{"HostConfig":{"PortBindings":{"invalid":[]}}}}"#,
    #"{"details":{"HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":true}]}}}}"#,
    #"{"details":{"HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":"70000"}]}}}}"#,
    #"{"details":{"Mounts":[{"Type":"bind","Source":"/data","Destination":false}]}}"#,
    #"{"ports":[{"container_port":"not-a-port"}]}"#,
])
func malformedConfigurationsAreRejected(payload: String) async throws {
    let mock = ReadOnlyDSM([(200, "{\"success\":true,\"data\":\(payload)}")])
    let client = await mock.client()
    try await client.login(username: "u", password: "p")
    await #expect(throws: SynologyError.malformedResponse) { try await client.configuration(containerName: "web") }
}
