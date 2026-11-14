import Foundation
import Testing
@testable import SynologyKit

struct QuickConnectTests {
    @Test func boundsComposeStreamThroughTheSameQuickConnectRelay() async throws {
        let discovery = QuickConnectReplies([
            #"[{"errno":0,"env":{"control_host":"usc.quickconnect.to"}}]"#,
            #"[{"errno":0,"env":{"relay_region":"us5"}}]"#
        ])
        let relay = QuickConnectReplies([
            "ok",
            #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"#,
            #"{"success":true,"data":{"sid":"fixture-session","synotoken":"fixture-token"}}"#,
            #"{"success":true,"data":{"SYNO.Docker.Project":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"},"SYNO.Docker.Container":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#,
            #"{"success":true,"data":{"SYNO.FileStation.List":{"path":"entry.cgi","minVersion":2,"maxVersion":2,"requestFormat":"JSON"},"SYNO.FileStation.CreateFolder":{"path":"entry.cgi","minVersion":2,"maxVersion":2,"requestFormat":"JSON"}}}"#,
            #"{"success":true,"data":{}}"#,
            #"{"success":true,"data":{"total":0,"offset":0,"files":[]}}"#,
            #"{"success":false,"error":{"code":408}}"#,
            #"{"success":true,"data":{"folders":[{"path":"/docker/new-project","isdir":true}]}}"#,
            #"{"success":true,"data":{"total":0,"offset":0,"files":[]}}"#,
            #"{"success":true,"data":{"name":"new-project","id":"00000000-0000-4000-8000-000000000001"}}"#,
            "Exit Code: 1"
        ])
        let client = try await QuickConnect.client(for: "test", discovery: discovery.send, relay: relay.send)
        try await client.login(username: "user", password: "password")
        await #expect(throws: SynologyError.composeBuildFailed(1)) {
            try await client.deployCompose(name: "new-project", directory: "/docker", yaml: "services: {}")
        }
        #expect(await relay.limits.last == SynologyClient.maximumComposeResponseBytes)
        let request = try #require(await relay.requests.last)
        #expect(request.url?.host == "test.us5.quickconnect.to")
        #expect(request.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "fixture-token")
        #expect(request.value(forHTTPHeaderField: "Origin") == "https://test.us5.quickconnect.to")
    }

    @Test func normalizesValidIDAndRejectsOtherURLComponents() throws {
        #expect(try QuickConnect.normalizedID("  My-NAS-01\n") == "my-nas-01")
        for input in ["", "1nas", "nas-", "-nas", "nas.test", "nas/name", "nas@other",
                      "nas:443", "nas%2f", "nas?query", "nas#fragment", "nás", "na s",
                      String(repeating: "a", count: 64)] {
            #expect(throws: QuickConnectError.invalidID) { try QuickConnect.normalizedID(input) }
        }
    }

    @Test func opensRelayBeforeSendingDSMLogin() async throws {
        let discovery = QuickConnectReplies([
            #"[{"errno":0,"env":{"control_host":"usc.quickconnect.to"}}]"#,
            #"[{"errno":0,"env":{"relay_region":"us5"},"server":{"pingpong_path":"/webman/pingpong.cgi"}}]"#
        ])
        let relay = QuickConnectReplies([
            "ok",
            #"{"success":true,"data":{"SYNO.API.Auth":{"path":"entry.cgi","minVersion":1,"maxVersion":7}}}"#,
            #"{"success":true,"data":{"sid":"synthetic-session","synotoken":"synthetic-token"}}"#,
            #"{"success":true,"data":{"SYNO.Docker.Container":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#,
            #"{"success":true,"data":{"containers":[]}}"#
        ])
        let client = try await QuickConnect.client(for: "Test-NAS", discovery: discovery.send, relay: relay.send)
        #expect(await relay.requests.count == 1)
        try await client.login(username: "local-account", password: "synthetic-password", otp: "123456")
        #expect(try await client.containers().isEmpty)
        let discoveryRequests = await discovery.requests
        #expect(discoveryRequests.compactMap { $0.url?.absoluteString } ==
                ["https://global.quickconnect.to/Serv.php", "https://usc.quickconnect.to/Serv.php"])
        for (index, request) in discoveryRequests.enumerated() {
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            let body = try #require(request.httpBody)
            #expect(!String(decoding: body, as: UTF8.self).contains("synthetic-password"))
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
            let parameters = try #require(payload.first)
            #expect(Set(parameters.keys) == ["version", "command", "id", "serverID", "stop_when_error",
                                             "stop_when_success", "is_gofile", "path"])
            #expect(parameters["id"] as? String == "mainapp_https")
            #expect(parameters["serverID"] as? String == "test-nas")
            #expect(parameters["command"] as? String == (index == 0 ? "get_server_info" : "request_tunnel"))
            #expect(parameters["stop_when_success"] as? Bool == (index == 1))
        }
        let requests = await relay.requests
        let origin = "https://test-nas.us5.quickconnect.to"
        #expect(requests.count == 5)
        #expect(requests.first?.url?.absoluteString == origin + "/webman/pingpong.cgi")
        #expect(requests.first?.httpMethod == "GET")
        #expect(requests.first?.httpBody == nil)
        for request in requests {
            #expect(request.url?.host == "test-nas.us5.quickconnect.to")
            #expect(request.value(forHTTPHeaderField: "Origin") == origin)
            #expect(request.value(forHTTPHeaderField: "Referer") == origin)
        }
        let loginRequest = try #require(requests.dropFirst(2).first)
        let loginBody = String(decoding: try #require(loginRequest.httpBody), as: UTF8.self)
        #expect(loginBody.contains("passwd=synthetic-password"))
        #expect(loginBody.contains("otp_code=123456"))
        #expect(requests.last?.value(forHTTPHeaderField: "X-SYNO-TOKEN") == "synthetic-token")
    }

    @Test func fallsBackToChinaDiscoveryBeforeOpeningTheRegionalRelay() async throws {
        let discovery = QuickConnectReplies([
            #"[{"errno":4}]"#,
            #"[{"errno":0,"env":{"control_host":"cnc.quickconnect.cn"}}]"#,
            #"[{"errno":0,"env":{"relay_region":"cn3","control_host":"cnc.quickconnect.cn"}}]"#
        ])
        let relay = QuickConnectReplies(["ok"])
        let client = try await QuickConnect.client(for: "test", discovery: discovery.send, relay: relay.send)
        #expect(client.endpoint.absoluteString == "https://test.cn3.quickconnect.cn")
        #expect(await discovery.requests.compactMap { $0.url?.host } ==
                ["global.quickconnect.to", "global.quickconnect.cn", "cnc.quickconnect.cn"])
        #expect(await relay.requests.first?.url?.absoluteString ==
                "https://test.cn3.quickconnect.cn/webman/pingpong.cgi?action=cors&quickconnect=true")
    }

    @Test func triesChinaWhenTheInternationalEntryTimesOut() async throws {
        let china = QuickConnectReplies([
            #"[{"errno":0,"env":{"control_host":"cnc.quickconnect.cn"}}]"#,
            #"[{"errno":0,"env":{"relay_region":"cn3"}}]"#
        ])
        let relay = QuickConnectReplies(["ok"])
        let client = try await QuickConnect.client(for: "test", discovery: { request, limit in
            if request.url?.host == "global.quickconnect.to" { throw URLError(.timedOut) }
            return try await china.send(request, limit: limit)
        }, relay: relay.send)
        #expect(client.endpoint.absoluteString == "https://test.cn3.quickconnect.cn")
        #expect(await china.requests.compactMap { $0.url?.host } == ["global.quickconnect.cn", "cnc.quickconnect.cn"])
    }

    @Test func rejectsUntrustedControlHostsWithoutCallingThem() async {
        for host in ["usc.quickconnect.to.attacker.invalid", "quickconnect.to", "evil@usc.quickconnect.to",
                     "usc.quickconnect.to:443", "usc.quickconnect.to/", "usc..quickconnect.to",
                     "https://usc.quickconnect.to", ".quickconnect.to", "１２３.quickconnect.to"] {
            let discovery = QuickConnectReplies([#"[{"errno":0,"env":{"control_host":"\#(host)"}}]"#])
            let relay = QuickConnectReplies([])
            await #expect(throws: QuickConnectError.unsafeRoute) {
                try await QuickConnect.client(for: "test", discovery: discovery.send, relay: relay.send)
            }
            #expect(await discovery.requests.count == 1)
            #expect(await relay.requests.isEmpty)
        }
    }

    @Test func rejectsUnexpectedRelayPathAndRegionBeforePing() async {
        let server = #"[{"errno":0,"env":{"control_host":"usc.quickconnect.to"}}]"#
        for (region, path) in [("us", "//outside.invalid/webman/pingpong.cgi"),
                               ("us", "/webman/../webapi/entry.cgi"),
                               ("us", "/webman/pingpong.cgi?secret=value"),
                               ("us.attacker", "/webman/pingpong.cgi"),
                               ("", "/webman/pingpong.cgi")] {
            let discovery = QuickConnectReplies([
                server,
                #"[{"errno":0,"env":{"relay_region":"\#(region)"},"server":{"pingpong_path":"\#(path)"}}]"#
            ])
            let relay = QuickConnectReplies([])
            await #expect(throws: QuickConnectError.unsafeRoute) {
                try await QuickConnect.client(for: "test", discovery: discovery.send, relay: relay.send)
            }
            #expect(await discovery.requests.count == 2)
            #expect(await relay.requests.isEmpty)
        }
    }

    @Test func rejectsRedirectsAndMalformedDiscoveryBeforeAuthentication() async {
        let relay = QuickConnectReplies([])
        let redirected: QuickConnect.Transport = { request, _ in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                                        headerFields: ["Location": "https://outside.invalid"]))
            return (Data(), response)
        }
        await #expect(throws: SynologyError.httpStatus(302)) {
            try await QuickConnect.client(for: "test", discovery: redirected, relay: relay.send)
        }
        let malformed = QuickConnectReplies(["<html>Unexpected portal</html>"])
        await #expect(throws: QuickConnectError.invalidResponse) {
            try await QuickConnect.client(for: "test", discovery: malformed.send, relay: relay.send)
        }
        let unavailable = QuickConnectReplies([#"[{"errno":17}]"#])
        await #expect(throws: QuickConnectError.unavailable(17)) {
            try await QuickConnect.client(for: "test", discovery: unavailable.send, relay: relay.send)
        }
        #expect(await relay.requests.isEmpty)
    }
}

private actor QuickConnectReplies {
    private var replies: [String]
    private(set) var requests: [URLRequest] = []
    private(set) var limits: [Int?] = []

    init(_ replies: [String]) { self.replies = replies }

    func send(_ request: URLRequest, limit: Int?) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        limits.append(limit)
        let url = try #require(request.url)
        _ = try #require(replies.first)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(replies.removeFirst().utf8), response)
    }
}
