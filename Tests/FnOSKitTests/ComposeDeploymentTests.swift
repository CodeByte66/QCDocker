import Foundation
import Testing
@testable import FnOSKit

struct ComposeDeploymentTests {
    private let projectName = "sample-project"
    private let parent = "/vol1/1000/工作 区"
    private let yaml = "services:\n  example:\n    image: busybox:latest\n"
    private let list = "appcgi.dockermgr.composeList"
    private let fileList = "file.ls"
    private let mkdir = "file.mkdir"
    private let checkUpload = "file.checkUpload"
    private let existingFile = "appcgi.dockermgr.composeExistingFile"
    private let download = "file.download"
    private let create = "appcgi.dockermgr.composeCreate"
    private let build = "appcgi.dockermgr.composeBuild"
    private let success = #"{"result":"succ"}"#
    private let signedDownload = #"{"result":"succ","download":[{"uri":"/download/synthetic"}]}"#

    private func reply(status: String, running: Int, file: String? = nil) throws -> String {
        let count = status == "created" ? 0 : 1
        var project: [String: Any] = ["Name": projectName, "Status": status,
            "ConfigFiles": file ?? parent + "/" + projectName + "/docker-compose.yml"]
        if status != "created" { project["Containers"] = ["total": count, "running": running] }
        let envelope: [String: Any] = ["result": "succ", "rsp": [project]]
        return String(decoding: try JSONSerialization.data(withJSONObject: envelope), as: UTF8.self)
    }

    @Test func deployUsesFreshDirectoryAndSignedUploadBeforeBuild() async throws {
        let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
            list: [success, try reply(status: "created", running: 0), try reply(status: "ready", running: 1)],
            fileList: [#"{"result":"succ","rsp":[]}"#],
            mkdir: [success], checkUpload: [#"{"result":"succ","uploadName":"docker-compose.yml.~#2","from":0}"#],
            existingFile: [#"{"result":"succ","rsp":{"ConfigFiles":"docker-compose.yml"}}"#],
            download: [signedDownload], create: [success], build: [success]
        ])
        let client = FnOSClient(endpoint: URL(string: "https://nas:5667")!, transport: transport, uploadCompose: { request in
            #expect(await transport.signedMethods == [list, fileList, mkdir, checkUpload])
            #expect(request.url?.absoluteString == "https://nas:5667/upload")
            #expect(request.httpMethod == "POST")
            let expectedPath = "/vol1/1000/%E5%B7%A5%E4%BD%9C%20%E5%8C%BA/sample-project/docker-compose.yml.~#2"
            #expect(request.value(forHTTPHeaderField: "Trim-Path") == expectedPath)
            #expect(request.value(forHTTPHeaderField: "Trim-From") == "0")
            #expect(request.value(forHTTPHeaderField: "Trim-Overwrite") == "0")
            #expect(request.value(forHTTPHeaderField: "Trim-Token") == "synthetic-token")
            let signed = FnOSClient.signedMessage(Data(expectedPath.utf8), secret: transport.secret)
            #expect(request.value(forHTTPHeaderField: "Trim-Sign") == String(signed.prefix(44)))
            let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(body.contains(#"name="trim-upload-file"; filename="docker-compose.yml""#))
            #expect(body.contains("\r\n\r\n" + yaml + "\r\n--"))
        }, readCompose: { request, cap in
            #expect(request.url?.absoluteString == "https://nas:5667/download/synthetic")
            #expect(request.value(forHTTPHeaderField: "Cookie") == "fnos-token=synthetic-token")
            #expect(cap == yaml.utf8.count)
            return Data(yaml.utf8)
        })
        try await client.login(username: "tester", password: "synthetic-only")
        try await client.deployCompose(name: projectName, directory: parent, yaml: yaml)
        #expect(await transport.signedMethods == [list, fileList, mkdir, checkUpload, existingFile, download, create, list, build, list])
        let requests = try await transport.signedRequests.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        let path = parent + "/" + projectName
        #expect(requests[1]["path"] as? String == parent)
        #expect(requests[2]["path"] as? String == path)
        #expect(requests[3]["path"] as? String == path + "/docker-compose.yml")
        #expect(requests[3]["overwrite"] as? Int == 0)
        #expect(requests[5]["files"] as? [String] == [path + "/docker-compose.yml"])
        #expect(requests[6]["folder"] as? String == path)
        #expect(requests[6]["file"] as? String == "docker-compose.yml")
        #expect(requests[6]["auto_build"] as? Bool == false)
        #expect(requests[8]["project_name"] as? String == projectName)
    }

    @Test func conflictingProjectOrUntrustedUploadNeverMutatesFurther() async throws {
        let sameName = try SimulatedNAS(requireOTP: false, composeResponse: reply(status: "ready", running: 1))
        let existingClient = FnOSClient(endpoint: URL(string: "https://nas")!, transport: sameName, uploadCompose: { _ in
            Issue.record("Existing project must not upload")
        })
        try await existingClient.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.composeDestinationExists) {
            try await existingClient.deployCompose(name: projectName, directory: parent, yaml: yaml)
        }
        #expect(await sameName.signedMethods == [list])
        let sameFolder = try SimulatedNAS(requireOTP: false,
            imageResponses: [fileList: [#"{"result":"succ","rsp":[{"name":"sample-project"}]}"#]])
        let folderClient = FnOSClient(endpoint: URL(string: "https://nas")!, transport: sameFolder, uploadCompose: { _ in
            Issue.record("Existing path must not upload")
        })
        try await folderClient.login(username: "tester", password: "synthetic-only")
        await #expect(throws: FnOSError.composeDestinationExists) {
            try await folderClient.deployCompose(name: projectName, directory: parent, yaml: yaml)
        }
        #expect(await sameFolder.signedMethods == [list, fileList])
        for response in [#"{"result":"succ","skip":1}"#, #"{"result":"succ","from":1024}"#, #"{"result":"succ","uploadName":"../other.yml"}"#] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
                fileList: [#"{"result":"succ","rsp":[]}"#], mkdir: [success], checkUpload: [response]
            ])
            let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport, uploadCompose: { _ in
                Issue.record("Untrusted upload reservation must not upload")
            })
            try await client.login(username: "tester", password: "synthetic-only")
            await #expect(throws: FnOSError.composeStageFailed("上传 YAML", nil)) {
                try await client.deployCompose(name: projectName, directory: parent, yaml: yaml)
            }
            #expect(await transport.signedMethods == [list, fileList, mkdir, checkUpload])
        }
    }

    @Test func exactProjectFileIsRequiredBeforeBuildAndFailedBuildIsNotRetried() async throws {
        let ok = #"{"result":"succ","rsp":{"ConfigFiles":"docker-compose.yml"}}"#
        for (file, buildReplies, failureStage) in [
            ("/vol1/1000/other/docker-compose.yml", [success], "核对新项目"),
            (parent + "/" + projectName + "/docker-compose.yml", [#"{"result":"fail","errno":101}"#], "启动项目")
        ] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
                list: [success, try reply(status: "created", running: 0, file: file)],
                fileList: [#"{"result":"succ","rsp":[]}"#],
                mkdir: [success], checkUpload: [success], existingFile: [ok], download: [signedDownload],
                create: [success], build: buildReplies
            ])
            let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport,
                                    uploadCompose: { _ in }, readCompose: { _, _ in Data(yaml.utf8) })
            try await client.login(username: "tester", password: "synthetic-only")
            await #expect(throws: FnOSError.composeStageFailed(failureStage, failureStage == "启动项目" ? 101 : nil)) {
                try await client.deployCompose(name: projectName, directory: parent, yaml: yaml)
            }
            #expect(await transport.signedMethods.filter { $0 == build }.count == (failureStage == "启动项目" ? 1 : 0))
        }
    }

    @Test func untrustedDownloadOrDifferentYAMLDoesNotCreateProject() async throws {
        for uri in ["https://unrelated.invalid/file", "http://nas/downgrade", "//unrelated.invalid/file", "/file"] {
            let transport = try SimulatedNAS(requireOTP: false, imageResponses: [
                fileList: [#"{"result":"succ","rsp":[]}"#], mkdir: [success], checkUpload: [success],
                existingFile: [#"{"result":"succ","rsp":{"ConfigFiles":"docker-compose.yml"}}"#],
                download: ["{\"result\":\"succ\",\"download\":[{\"uri\":\"\(uri)\"}]}"]
            ])
            let client = FnOSClient(endpoint: URL(string: "https://nas")!, transport: transport,
                                    uploadCompose: { _ in }, readCompose: { _, _ in
                #expect(uri == "/file")
                return Data("different content".utf8)
            })
            try await client.login(username: "tester", password: "synthetic-only")
            await #expect(throws: FnOSError.composeStageFailed("上传 YAML", nil)) {
                try await client.deployCompose(name: projectName, directory: parent, yaml: yaml)
            }
            #expect(await transport.signedMethods == [list, fileList, mkdir, checkUpload, existingFile, download])
        }
    }

    @Test func composeProgressNeverCompletesBeforeTerminalSuccess() throws {
        var accumulator = ListResponseAccumulator(kind: .composeAction)
        #expect(try accumulator.append(Data(#"{"reqid":"1","result":"doing","rsp":["processing"]}"#.utf8), matching: "1") == nil)
        #expect(try accumulator.append(Data(#"{"reqid":"1","rsp":["still active"]}"#.utf8), matching: "1") == nil)
        let terminal = Data(#"{"reqid":"1","result":"succ"}"#.utf8)
        #expect(try accumulator.append(terminal, matching: "1") == terminal)
    }

    @Test func aCreatedProjectCanBeListedBeforeItsContainerCountersExist() throws {
        let row: [String: Any] = ["Name": projectName, "Status": "created",
                                  "ConfigFiles": parent + "/" + projectName + "/docker-compose.yml"]
        let project = try #require(FnOSClient.decodeProjects(["rsp": [row]]).first)
        #expect(project.totalContainers == 0)
        #expect(project.runningContainers == nil)
        #expect(project.exitedContainers == nil)
        for counters: [String: Any] in [["total": true], ["total": -1], ["running": 0]] {
            var bad = row
            bad["Containers"] = counters
            #expect(throws: FnOSError.invalidResponse) { try FnOSClient.decodeProjects(["rsp": [bad]]) }
        }
    }
}
