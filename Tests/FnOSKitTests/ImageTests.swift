import Foundation
import Testing
@testable import FnOSKit

struct ImageTests {
    private let imageList = "appcgi.dockermgr.imageList"
    private let downloads = "appcgi.dockermgr.imageDownloadList"
    private let pull = "appcgi.dockermgr.imagePull"
    private let empty = #"{"result":"succ","rsp":[]}"#
    private let installed = #"{"result":"succ","rsp":[{"Id":"sha256:synthetic","RepoTags":["library/example:1"],"Size":1024,"Created":1770000000}]}"#

    private func client(_ transport: SimulatedNAS) async throws -> FnOSClient {
        let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport)
        try await client.login(username: "tester", password: "synthetic-only")
        return client
    }

    @Test func signedImageRegistryAndTagQueriesUseConfirmedPayloads() async throws {
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
            imageList: [installed],
            "appcgi.dockermgr.registryHubRepoList": [#"{"result":"succ","rsp":{"count":1,"summaries":[{"slug":"library/example","short_description":"Synthetic description","star_count":7,"pull_count":99}]}}"#],
            "appcgi.dockermgr.registryHubTagList": [#"{"result":"succ","rsp":{"tags":["1","latest"]}}"#]
        ])
        let client = try await client(transport)
        let images = try await client.images()
        #expect(images.first?.id == "sha256:synthetic")
        #expect(images.first?.repoTags == ["library/example:1"])
        #expect(images.first?.sizeBytes == 1024)
        #expect(images.first?.created == 1770000000)
        let page = try await client.searchImages(keyword: "example", page: 2, pageSize: 20)
        #expect(page.total == 1)
        #expect(page.repositories.first?.slug == "library/example")
        #expect(page.repositories.first?.shortDescription == "Synthetic description")
        #expect(page.repositories.first?.starCount == 7)
        #expect(page.repositories.first?.pullCount == "99")
        #expect(try await client.imageTags(repository: "library/example") == ["1", "latest"])
        let requests = try await transport.signedRequests.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(Set(requests[0].keys) == ["req", "reqid"])
        #expect(Set(requests[1].keys) == ["req", "reqid", "key", "page", "pageSize"])
        #expect(requests[1]["key"] as? String == "example")
        #expect(requests[1]["page"] as? Int == 2)
        #expect(Set(requests[2].keys) == ["req", "reqid", "repo"])
        #expect(requests[2]["repo"] as? String == "library/example")
        try await client.logout()
    }

    @Test func pullAcknowledgementAndTaskDisappearanceAreNotInstallation() async throws {
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
            imageList: [empty, empty, installed],
            downloads: [empty,
                        #"{"result":"succ","rsp":[{"name":"library/example:1","id":"job-1","action":0,"status":0,"current":10,"total":100}]}"#,
                        #"{"result":"succ","rsp":[{"name":"library/example:1","action":0,"status":9}]}"#,
                        empty, empty],
            pull: [#"{"result":"succ"}"#]
        ])
        let client = try await client(transport)
        let request = try await client.startImagePull(repository: "library/example", tag: "1")
        #expect(request.reference == "library/example:1")
        if case .downloading(let task) = try await client.imagePullStatus(for: request) {
            #expect(task.currentBytes == 10)
            #expect(task.totalBytes == 100)
        } else { Issue.record("Expected active download") }
        if case .unknown(let task) = try await client.imagePullStatus(for: request) { #expect(task.status == 9) }
        else { Issue.record("Unknown task status must not be success") }
        #expect(try await client.imagePullStatus(for: request) == .pending)
        if case .available(let image) = try await client.imagePullStatus(for: request) {
            #expect(image.repoTags.contains(request.reference))
        } else { Issue.record("Expected imageList-confirmed availability") }
        #expect(await transport.signedMethods.filter { $0 == pull }.count == 1)
        let pullRequests = try await transport.signedRequests.compactMap { bytes -> [String: Any]? in
            let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            return fields["req"] as? String == pull ? fields : nil
        }
        #expect(Set(pullRequests[0].keys) == ["req", "reqid", "fromImage", "tag"])
        #expect(pullRequests[0]["fromImage"] as? String == "library/example")
        #expect(pullRequests[0]["tag"] as? String == "1")
        try await client.logout()
    }

    @Test func knownFailedTasksNeverReportAvailableOrRetry() async throws {
        for status in [-1, -2, -3] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
                imageList: [empty], downloads: [empty, "{\"result\":\"succ\",\"rsp\":[{\"name\":\"library/example:1\",\"action\":0,\"status\":\(status)}]}"], pull: [#"{"result":"succ"}"#]
            ])
            let client = try await client(transport)
            let request = try await client.startImagePull(repository: "library/example", tag: "1")
            if case .failed(let task) = try await client.imagePullStatus(for: request) { #expect(task.status == status) }
            else { Issue.record("Failed task must not report installation") }
            #expect(await transport.signedMethods == [imageList, downloads, pull, downloads])
            try await client.logout()
        }
    }

    @Test func existingImagesAndTasksPreventDuplicatePulls() async throws {
        let existingImage = try SimulatedNAS(requireOTP: false, imageResponses: [imageList: [installed]])
        let imageClient = try await client(existingImage)
        await #expect(throws: FnOSError.imageAlreadyPresent) { try await imageClient.startImagePull(repository: "library/example", tag: "1") }
        #expect(await existingImage.signedMethods == [imageList])
        #expect(await existingImage.closeCount == 0)
        try await imageClient.logout()
        let existingTask = try SimulatedNAS(requireOTP: false, imageResponses: [imageList: [empty], downloads: [#"{"result":"succ","rsp":[{"name":"library/example:1","action":0,"status":0}]}"#]])
        let taskClient = try await client(existingTask)
        await #expect(throws: FnOSError.imagePullAlreadyExists) { try await taskClient.startImagePull(repository: "library/example", tag: "1") }
        #expect(await existingTask.signedMethods == [imageList, downloads])
        #expect(await existingTask.closeCount == 0)
        try await taskClient.logout()
    }

    @Test func pullFailureOrLostAcknowledgementClearsSessionWithoutReplay() async throws {
        for (replies, error) in [([#"{"result":"fail","errno":123}"#], FnOSError.rejected(123)), ([], FnOSError.timeout)] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: [imageList: [empty], downloads: [empty], pull: replies])
            let client = try await client(transport)
            await #expect(throws: error) { try await client.startImagePull(repository: "library/example", tag: "1") }
            await #expect(throws: FnOSError.notAuthenticated) { try await client.images() }
            #expect(await transport.signedMethods.filter { $0 == pull }.count == 1)
            #expect(await transport.closeCount == 1)
        }
    }

    @Test func invalidImageRequestsDoNotTouchTransport() async throws {
        let transport = try SimulatedNAS(requireOTP: false)
        let client = try await client(transport)
        for name in ["", "a b", "repo\n", "https://registry/repo", "user@registry/repo", "repo:latest", "repo@sha256:abc"] {
            await #expect(throws: FnOSError.invalidImageRequest) { try await client.startImagePull(repository: name, tag: "1") }
        }
        for tag in ["", "-bad", "bad/tag", "valid\n", String(repeating: "a", count: 129)] {
            await #expect(throws: FnOSError.invalidImageRequest) { try await client.startImagePull(repository: "library/example", tag: tag) }
        }
        await #expect(throws: FnOSError.invalidImageRequest) { try await client.searchImages(keyword: "test", page: 0) }
        await #expect(throws: FnOSError.invalidImageRequest) { try await client.searchImages(keyword: "test", pageSize: 101) }
        #expect(await transport.signedMethods.isEmpty)
        #expect(await transport.closeCount == 0)
        #expect(FnOSImageDecoder.validRepository("registry.example:5000/team/image"))
        try await client.logout()
    }

    @Test func malformedImageAndMarketFieldsAreRejected() throws {
        for row: [String: Any] in [["Id": ""], ["Id": "a", "id": "b"], ["Id": "a", "RepoTags": [1]], ["Id": "a", "Size": true], ["Id": "a", "Size": -1], ["Id": "a", "Created": 1.5]] {
            #expect(throws: FnOSError.invalidResponse) { try FnOSImageDecoder.images(["rsp": [row]]) }
        }
        for payload: [String: Any] in [[:], ["count": 0], ["summaries": []], ["count": true, "summaries": []], ["count": 1, "summaries": [["slug": ""]]], ["count": 1, "summaries": [["slug": "ok", "pull_count": String(repeating: "x", count: 33)]]], ["count": 1, "summaries": [["slug": "ok", "pull_count": true]]]] {
            #expect(throws: FnOSError.invalidResponse) { try FnOSImageDecoder.repositories(["rsp": payload]) }
        }
        #expect(try FnOSImageDecoder.repositories(["rsp": ["count": 0, "summaries": []]]).repositories.isEmpty)
        #expect(try FnOSImageDecoder.repositories(["rsp": ["count": 1, "summaries": [["slug": "ok", "pull_count": "1.2M"]]]]).repositories[0].pullCount == "1.2M")
        #expect(throws: FnOSError.invalidResponse) { try FnOSImageDecoder.tags(["rsp": ["tags": [NSNull()]]]) }
        #expect(throws: FnOSError.invalidResponse) { try FnOSImageDecoder.downloads(["rsp": [["name": "a:1", "action": 0, "status": true]]]) }
    }

    @Test func registryDiagnosticsExposeTypesAndFirstBadRowWithoutValues() throws {
        let good: [String: Any] = ["slug": "private-repository", "short_description": "private-description", "star_count": 10]
        let bad: [String: Any] = ["slug": "private-repository", "pull_count": String(repeating: "x", count: 33), "private-key": "private-token"]
        let shape = FnOSImageDecoder.registryShape(["reqid": "private-id", "result": "private-result", "rsp": ["count": 5, "summaries": [good, good, good, good, bad]], "private-key": "private-secret"])
        #expect(shape.contains("first-invalid-row=4"))
        #expect(shape.contains("summaries[4].pullCount=string"))
        #expect(shape.contains("rsp.count=number"))
        #expect(!shape.contains("private"))
        let collision = FnOSImageDecoder.registryShape(["rsp": ["count": 1, "summaries": [["Slug": "private-a", "slug": "private-b"]]]])
        #expect(collision.contains("normalized-key-collision"))
        #expect(!collision.contains("private"))
    }

    @Test func registryDiagnosticsPreserveFailureStageAndClearSession() async throws {
        for (body, stage) in [
            (#"{"result":"succ","rsp":{"count":1,"summaries":[{"slug":"private-name","pull_count":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}]}}"#, "registry-rows:"),
            (#"{"rsp":{"count":0,"summaries":[]}}"#, "registry-response-envelope:")
        ] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: ["appcgi.dockermgr.registryHubRepoList": [body]])
            let client = try await client(transport)
            do {
                _ = try await client.searchImages(keyword: "private-query")
                Issue.record("Malformed registry reply unexpectedly succeeded")
            } catch FnOSError.imageResponseMismatch(let shape) {
                #expect(shape.hasPrefix(stage))
                #expect(!shape.contains("private"))
            }
            #expect(await transport.closeCount == 1)
            await #expect(throws: FnOSError.notAuthenticated) { try await client.images() }
        }
    }
}
