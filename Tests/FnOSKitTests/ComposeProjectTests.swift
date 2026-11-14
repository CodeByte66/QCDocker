import Foundation
import QCCore
import Testing
@testable import FnOSKit

struct ComposeProjectTests {
    private let name = "sample-project"
    private let path = "/vol1/1000/sample-project/docker-compose.yml"
    private let list = "appcgi.dockermgr.composeList"
    private let roster = "appcgi.dockermgr.composeContainers"
    private let start = "appcgi.dockermgr.composeStart"
    private let stop = "appcgi.dockermgr.composeStop"
    private let success = #"{"result":"succ"}"#

    @Test func loadsOnlyTheNativeRosterForTheVerifiedProject() async throws {
        let project = lookup(configFile: String(path.dropFirst()))
        let (client, transport) = try await connect([
            list: [project, project], roster: [members("running", "running")]
        ])
        let result = try await client.projectContainers(name: name, configFile: path)
        #expect(result == [
            ManagedContainer(id: "service-a", name: "sample-project-a-1", image: "busybox:1", state: "running"),
            ManagedContainer(id: "service-b", name: "sample-project-b-1", image: "", state: "running")
        ])
        #expect(await transport.signedMethods == [list, roster, list])
        let requestBytes = try #require(await transport.signedRequests.dropFirst().first)
        let request = try #require(JSONSerialization.jsonObject(with: requestBytes) as? [String: String])
        #expect(Set(request.keys) == ["req", "reqid", "project_name"])
        #expect(request["project_name"] == name)
    }

    @Test func rereadsIdentityBeforeSendingANameOnlyCommand() async throws {
        let (client, transport) = try await connect([
            list: [lookup(), lookup(configFile: "/vol1/other/sample-project/docker-compose.yml")],
            roster: [members("running", "running")]
        ])
        await #expect(throws: FnOSError.composeProjectChanged) {
            try await client.performProject(.stop, name: name, configFile: path)
        }
        #expect(await transport.signedMethods == [list, roster, list])
        #expect(await transport.closeCount == 0)
    }

    @Test func refusesAnUnbuiltProjectWithoutStartingIt() async throws {
        let unbuilt = lookup(total: 0)
        let (client, transport) = try await connect([list: [unbuilt, unbuilt], roster: [success]])
        await #expect(throws: FnOSError.composeProjectHasNoContainers) {
            try await client.performProject(.start, name: name, configFile: path)
        }
        #expect(await transport.signedMethods == [list, roster, list])
    }

    @Test func projectMembershipCanNeverCrossAReportedDockerProjectLabel() async throws {
        let (client, transport) = try await connect([
            list: [lookup()], roster: [members("running", "running", label: "unrelated-project")]
        ])
        await #expect(throws: FnOSError.composeProjectChanged) {
            try await client.performProject(.stop, name: name, configFile: path)
        }
        #expect(await transport.signedMethods == [list, roster])
    }

    @Test(arguments: [ComposeProjectAction.start, .stop])
    func verifiesTheSameMembersAfterOneNativeCommand(_ action: ComposeProjectAction) async throws {
        let before = action == .start ? members("exited", "stopped") : members("running", "running")
        let after = action == .start ? members("running", "running") : members("exited", "stopped")
        let method = action == .start ? start : stop
        let project = lookup()
        let (client, transport) = try await connect([
            list: [project, project, project, project], roster: [before, after], method: [success]
        ])
        try await client.performProject(action, name: name, configFile: path)
        #expect(await transport.signedMethods == [list, roster, list, method, list, roster, list])
        let requestBytes = try #require(await transport.signedRequests.dropFirst(3).first)
        let request = try #require(JSONSerialization.jsonObject(with: requestBytes) as? [String: String])
        #expect(Set(request.keys) == ["req", "reqid", "project_name"])
        #expect(request["project_name"] == name)
    }

    @Test func rejectsReplacementContainersEvenWhenBothAreRunning() async throws {
        let project = lookup()
        let (client, transport) = try await connect([
            list: [project, project, project, project],
            roster: [members("exited", "exited"), members("running", "running", secondID: "replacement")],
            start: [success]
        ])
        await #expect(throws: FnOSError.composeProjectChanged) {
            try await client.performProject(.start, name: name, configFile: path)
        }
        #expect(await transport.signedMethods.filter { $0 == start }.count == 1)
    }

    @Test func stopAllowsAnAlreadyCreatedMemberToRemainCreated() async throws {
        let project = lookup()
        let (client, transport) = try await connect([
            list: [project, project, project, project],
            roster: [members("running", "created"), members("exited", "created")], stop: [success]
        ])
        try await client.performProject(.stop, name: name, configFile: path)
        #expect(await transport.signedMethods == [list, roster, list, stop, list, roster, list])
    }

    @Test func stopWaitsForANewlyCreatedStateToReachAStoppedState() async throws {
        let project = lookup()
        let (client, transport) = try await connect([
            list: Array(repeating: project, count: 6),
            roster: [members("running", "running"), members("exited", "created"), members("exited", "exited")],
            stop: [success]
        ])
        try await client.performProject(.stop, name: name, configFile: path)
        #expect(await transport.signedMethods == [list, roster, list, stop, list, roster, list, list, roster, list])
    }

    @Test func transportFailureDoesNotReplayAnUnconfirmedCommand() async throws {
        let project = lookup()
        let (client, transport) = try await connect([
            list: [project, project], roster: [members("running", "running")], stop: []
        ])
        await #expect(throws: FnOSError.timeout) {
            try await client.performProject(.stop, name: name, configFile: path)
        }
        await #expect(throws: FnOSError.notAuthenticated) {
            _ = try await client.projectContainers(name: name, configFile: path)
        }
        #expect(await transport.signedMethods == [list, roster, list, stop])
    }

    private func connect(_ replies: [String: [String]]) async throws -> (FnOSClient, SimulatedNAS) {
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: replies)
        let client = FnOSClient(endpoint: URL(string: "https://nas:5667")!, transport: transport)
        try await client.login(username: "tester", password: "synthetic-only")
        return (client, transport)
    }

    private func lookup(configFile: String? = nil, total: Int = 2) -> String {
        """
        {"result":"succ","rsp":[{"Name":"\(name)","Status":"ready",
          "ConfigFiles":"\(configFile ?? path)","Containers":{"total":\(total)}}]}
        """
    }

    private func members(_ first: String, _ second: String, secondID: String = "service-b",
                         label: String = "sample-project") -> String {
        """
        {"result":"succ","rsp":[
          {"Id":"service-a","Names":["/sample-project-a-1"],"Image":"busybox:1","State":"\(first)",
           "Labels":{"com.docker.compose.project":"\(label)"}},
          {"id":"\(secondID)","name":"sample-project-b-1","state":"\(second)"}
        ]}
        """
    }
}
