import XCTest
import Security
@testable import QCDocker

final class ComposeDraftTests: XCTestCase {
    func testDeploymentValidatesTargetAndPreservesYAML() throws {
        let yaml = "services:\n  worker:\n    image: busybox:latest\n"
        let deployment = try ComposeDeployment(name: " demo-01 ", directory: "/docker/项目/", yaml: yaml)
        XCTAssertEqual(deployment.projectDirectory, "/docker/项目/demo-01")
        XCTAssertEqual(deployment.yaml, yaml)
        for directory in ["/", "docker/cont", "/docker/../private", "/docker//app", "/docker/./app"] {
            XCTAssertThrowsError(try ComposeDeployment(name: "demo", directory: directory, yaml: yaml))
        }
        XCTAssertThrowsError(try ComposeDeployment(name: "-demo", directory: "/docker", yaml: yaml))
        XCTAssertThrowsError(try ComposeDeployment(name: "demo", directory: "/docker", yaml: " \n"))
    }

    func testImportPreservesUTF8AndRejectsUnreadableOrOversizedYAML() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("compose.yml")
        let yaml = "# 测试\nservices:\n  web:\n    image: nginx:alpine\n"
        try Data(yaml.utf8).write(to: file)
        XCTAssertEqual(try ComposeYAML.read(from: file), yaml)
        for data in [Data([0xff]), Data(repeating: 65, count: 1_024 * 1_024 + 1), Data(" \n".utf8)] {
            try data.write(to: file)
            XCTAssertThrowsError(try ComposeYAML.read(from: file))
        }
    }

    @MainActor
    func testDraftLibraryPersistsUpdatesAndDeletesByID() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = ComposeDraftLibrary(directory: folder)
        let yaml = "# 媒体服务\r\nservices:\r\n  web:\r\n    image: nginx:alpine\r\n"

        XCTAssertEqual(try library.load(), [])
        let first = try library.save(name: " 媒体 Stack \n", yaml: yaml)
        XCTAssertEqual(first.name, "媒体 Stack")
        XCTAssertEqual(first.yaml, yaml)

        let reopened = ComposeDraftLibrary(directory: folder)
        let restored = try reopened.load()
        XCTAssertEqual(restored, [first])
        XCTAssertEqual(Data(try XCTUnwrap(restored.first).yaml.utf8), Data(yaml.utf8))
        XCTAssertThrowsError(try reopened.save(name: "媒体 STACK", yaml: "services: {}\n"))
        XCTAssertEqual(try reopened.load(), [first])

        let secondYAML = "services: {}\n"
        let updated = try reopened.save(name: first.name, yaml: secondYAML, replacing: first.id)
        XCTAssertEqual(updated.id, first.id)
        XCTAssertEqual(updated.yaml, secondYAML)
        XCTAssertEqual(try library.load(), [updated])

        try reopened.remove(id: first.id)
        XCTAssertThrowsError(try reopened.save(name: first.name, yaml: yaml, replacing: first.id))
        XCTAssertEqual(try ComposeDraftLibrary(directory: folder).load(), [])
    }

    @MainActor
    func testInvalidDraftLeavesSavedContentIntact() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = ComposeDraftLibrary(directory: folder)
        let valid = try library.save(name: "保留项目", yaml: "services: {}\n")
        let oversized = String(repeating: "界", count: ComposeYAML.maximumBytes / 3 + 1)

        for yaml in [" \n", oversized] {
            XCTAssertThrowsError(try library.save(name: valid.name, yaml: yaml, replacing: valid.id))
        }
        XCTAssertEqual(try library.load(), [valid])
    }

    @MainActor
    func testCorruptDraftLibraryCannotBeOverwrittenBySave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = ComposeDraftLibrary(directory: folder)
        let existing = try library.save(name: "原有项目", yaml: "services: {}\n")
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(contents.count, 1)
        let file = try XCTUnwrap(contents.first)
        let corrupt = Data([0xff, 0x00, 0xef])
        try corrupt.write(to: file)

        XCTAssertThrowsError(try library.load())
        XCTAssertThrowsError(try library.save(name: "新项目", yaml: "services: {}\n"))
        XCTAssertThrowsError(try library.remove(id: existing.id))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }
}

final class EndpointTests: XCTestCase {
    func testHTTPSAndExplicitHTTP() throws {
        XCTAssertEqual(try validatedEndpoint("https://nas.local:5001", allowHTTP: false).host, "nas.local")
        XCTAssertThrowsError(try validatedEndpoint("http://192.168.1.2:5000", allowHTTP: false))
        XCTAssertEqual(try validatedEndpoint("http://192.168.1.2:5000", allowHTTP: true).scheme, "http")
    }

    func testRejectCredentialURLsAndUnexpectedPaths() {
        for input in ["https://user:secret@nas.local", "https://nas.local/?secret=x", "https://nas.local/#x", "https://nas.local/webman", "ftp://nas.local", "https://nas.local:0", "https://nas.local:99999", "nas.local"] {
            XCTAssertThrowsError(try validatedEndpoint(input, allowHTTP: true), input)
        }
    }

    func testVendorPortalAddressesCannotBeUsedForNativeLogin() {
        for address in ["https://quickconnect.to/", "https://quickconnect.cn/test", "https://FNOS.net./"] {
            XCTAssertThrowsError(try validatedEndpoint(address, allowHTTP: false)) {
                guard case ConnectionError.vendorPortalAddress = $0 else {
                    return XCTFail("Expected the browser portal error.")
                }
            }
        }
    }

    func testFNIDBuildsOnlyAValidHTTPSSubdomain() throws {
        XCTAssertEqual(try fnConnectEndpoint(" Demo-NAS01 \n").absoluteString, "https://demo-nas01.fnos.net")
        let maxID = String(repeating: "a", count: 63)
        XCTAssertEqual(try fnConnectEndpoint(maxID).host, maxID + ".fnos.net")
        for invalid in ["", "-nas", "nas-", "a_b", "a\nb", "a.b", "Key", "飞牛", "nas:5667", "https://evil.example",
                        "nas@evil.example", "nas/other", "nas?other", "nas%2eother", String(repeating: "a", count: 64)] {
            XCTAssertThrowsError(try fnConnectEndpoint(invalid), invalid)
        }
    }
}

import QCCore
import FnOSKit
@testable import SynologyKit

@MainActor
final class ConnectionLifecycleTests: XCTestCase {
    private let container = ManagedContainer(id: "test", name: "test", image: "test:1", state: "running")

    private func model(_ client: FakeConnectionClient) -> ConnectionModel {
        let model = ConnectionModel(credentialStore: MemoryCredentialStore(), makeClient: { _, _, _ in client })
        model.address = "https://nas.local:5001"
        model.username = "tester"
        model.password = "temporary-password"
        model.otp = "123456"
        return model
    }

    func testInvalidAddressIdentifiesValidationStageWithoutLoggingIn() async {
        let client = FakeConnectionClient()
        let model = model(client)
        model.address = "not-a-url"
        await model.connect()
        XCTAssertTrue(model.message?.contains("连接未完成（地址校验）") == true)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.password.isEmpty)
        let counts = await client.counts()
        XCTAssertEqual(counts.logins, 0)
    }

    func testComposeDeployUsesConfirmedSessionAndRefreshesProjects() async throws {
        let client = FakeConnectionClient()
        let model = model(client)
        await model.connect()
        let request = try ComposeDeployment(name: "demo", directory: "/docker", yaml: "services: {}")
        let stale = await model.deployCompose(request, connectionID: UUID())
        XCTAssertFalse(stale)
        let before = await client.deployments
        XCTAssertTrue(before.isEmpty)
        let deployed = await model.deployCompose(request, connectionID: model.connectionID)
        XCTAssertTrue(deployed)
        let sent = await client.deployments
        XCTAssertEqual(sent, [request])
        XCTAssertEqual(model.projects?.first?.name, "example")
        XCTAssertTrue(model.message?.contains("已确认容器运行") == true)
    }

    func testProjectServiceLogsAndWholeProjectActionsStayOnConfirmedTarget() async throws {
        let alpha = ManagedContainer(id: "alpha-id", name: "alpha", image: "test:1", state: "running")
        let beta = ManagedContainer(id: "beta-id", name: "beta", image: "test:1", state: "running")
        let log = ContainerLogEntry(created: "now", stream: "stdout", text: "alpha health")
        let client = FakeConnectionClient(containerRows: [beta, container, alpha], logEntries: [alpha.name: [log]],
                                          projectMemberIDs: [alpha.id, beta.id])
        let model = model(client)
        await model.connect()
        await model.loadProjects()
        let project = try XCTUnwrap(model.projects?.first)
        let session = model.connectionID
        let stale = await model.performProject(.stop, project: project, connectionID: UUID())
        XCTAssertNil(stale)
        let wrongProject = ProjectSummary(name: project.name, status: project.status,
                                          containerCount: 2, identity: .synology("different-id"))
        let wrong = await model.performProject(.stop, project: wrongProject, connectionID: session)
        XCTAssertNil(wrong)
        let members = await model.loadProjectContainers(project, connectionID: session)
        XCTAssertEqual(members, [alpha, beta])
        let logs = await model.loadLogs(containerID: alpha.id)
        XCTAssertEqual(logs?.logs, [log])
        let stopped = await model.performProject(.stop, project: project, connectionID: session)
        XCTAssertEqual(stopped?.map(\.state), ["exited", "exited"])
        XCTAssertTrue(model.projects?.first?.matches(project) == true)
        let started = await model.performProject(.start, project: project, connectionID: session)
        XCTAssertEqual(started, [alpha, beta])
        XCTAssertTrue(model.containers.contains(container))
        let calls = await client.projectActions
        XCTAssertEqual(calls, [.stop, .start])
    }

    func testSingleProjectServiceActionsRefreshMembersAndProjectStatus() async throws {
        let alpha = ManagedContainer(id: "alpha-id", name: "alpha", image: "test:1", state: "running")
        let beta = ManagedContainer(id: "beta-id", name: "beta", image: "test:1", state: "running")
        let client = FakeConnectionClient(containerRows: [beta, container, alpha], projectMemberIDs: [alpha.id, beta.id])
        let model = model(client)
        await model.connect()
        await model.loadProjects()
        let project = try XCTUnwrap(model.projects?.first)
        let session = model.connectionID
        let members = await model.loadProjectContainers(project, connectionID: session)
        let selected = try XCTUnwrap(members?.first)
        XCTAssertEqual(selected, alpha)

        let configuration = await model.loadConfiguration(containerID: selected.id)
        XCTAssertNotNil(configuration)
        let inspected = await client.configurationRequests
        XCTAssertEqual(inspected, [alpha])

        for action in [ContainerAction.stop, .start, .restart] {
            await model.perform(action, container: selected)
            let updated = await model.loadProjectContainers(project, connectionID: session)
            XCTAssertEqual(updated?.map(\.id), [alpha.id, beta.id])
            XCTAssertEqual(updated?.first?.state, action == .stop ? "exited" : "running")
            XCTAssertEqual(updated?.last, beta)
            XCTAssertEqual(model.containers.first { $0.id == container.id }, container)
            XCTAssertEqual(model.projects?.first?.status, action == .stop ? "partial" : "running")
        }

        let actions = await client.containerActions
        XCTAssertEqual(actions.map(\.action), [.stop, .start, .restart])
        XCTAssertEqual(actions.map(\.container.id), [alpha.id, alpha.id, alpha.id])
        XCTAssertEqual(actions.map(\.container.state), ["running", "exited", "running"])
        let projectActions = await client.projectActions
        XCTAssertTrue(projectActions.isEmpty)
    }

    func testAmbiguousSynologyContainerNameNeverSendsAnAction() async {
        let duplicate = ManagedContainer(id: "different-id", name: container.name, image: container.image, state: "running")
        let client = FakeConnectionClient(containerRows: [container, duplicate])
        let model = model(client)
        await model.connect()
        await model.perform(.stop, container: container)
        let actions = await client.containerActions
        XCTAssertTrue(actions.isEmpty)
    }

    func testLoginFailureClearsCredentialsAndSession() async {
        let client = FakeConnectionClient(failure: .login)
        let model = model(client)
        await model.connect()
        XCTAssertFalse(model.connected)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)
        XCTAssertTrue(model.message?.contains("连接未完成（登录）") == true)
        XCTAssertFalse(model.message?.contains("请重新输入密码") == true)
        let counts = await client.counts()
        XCTAssertEqual(counts.logouts, 1)
    }

    func testFirstListFailureDoesNotPublishConnected() async {
        let client = FakeConnectionClient(failure: .list)
        let model = model(client)
        await model.connect()
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.containers.isEmpty)
        XCTAssertNil(model.activeVendor)
        XCTAssertTrue(model.message?.contains("连接未完成（读取容器列表）") == true)
        XCTAssertFalse(model.message?.contains("请重新输入密码") == true)
    }

    func testRefreshFailureInvalidatesSessionAndRejectsWrites() async {
        let client = FakeConnectionClient()
        let model = model(client)
        await model.connect()
        XCTAssertTrue(model.connected)
        await client.setFailure(.list)
        await model.refresh()
        await model.perform(.restart, container: container)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.containers.isEmpty)
        let counts = await client.counts()
        XCTAssertEqual(counts.actions, 0)
        XCTAssertEqual(counts.logouts, 1)
    }

    func testWriteFailureRequiresReconnectAndNeverReplays() async {
        let client = FakeConnectionClient(failure: .write)
        let model = model(client)
        await model.connect()
        await model.perform(.restart, container: container)
        await model.perform(.restart, container: container)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.message?.contains("重新登录核对") == true)
        let counts = await client.counts()
        XCTAssertEqual(counts.actions, 1)
    }

    func testConcurrentWritesAreRejectedWhileFirstIsPending() async {
        let started = AsyncStream<Void>.makeStream()
        let client = FakeConnectionClient(actionStarted: started.continuation)
        let model = model(client)
        await model.connect()
        let first = Task { await model.perform(.restart, container: container) }
        var events = started.stream.makeAsyncIterator()
        _ = await events.next()
        await model.perform(.restart, container: container)
        await client.releaseAction()
        await first.value
        let counts = await client.counts()
        XCTAssertEqual(counts.actions, 1)
        XCTAssertTrue(model.connected)
        XCTAssertFalse(model.busy)
    }

    func testVendorChangesCannotReplaceActiveClientWithoutDisconnect() async {
        let synology = FakeConnectionClient()
        let fnos = FakeConnectionClient()
        let model = ConnectionModel(credentialStore: MemoryCredentialStore(), makeClient: { vendor, _, _ in vendor == .synology ? synology : fnos })
        model.address = "https://nas.local:5001"
        model.username = "tester"
        model.password = "temporary-password"
        await model.connect()
        model.vendor = .fnos
        model.address = "https://other.local:5667"
        await model.connect()
        XCTAssertEqual(model.activeVendor, .synology)
        XCTAssertEqual(model.activeAddress, "https://nas.local:5001")
        await model.disconnect()
        model.username = "tester"
        model.password = "temporary-password"
        await model.connect()
        XCTAssertEqual(model.activeVendor, .fnos)
        let first = await synology.counts()
        let second = await fnos.counts()
        XCTAssertEqual(first.logins, 1)
        XCTAssertEqual(first.logouts, 1)
        XCTAssertEqual(second.logins, 1)
    }

    func testReadOnlyResultsAndDisconnectCleanup() async {
        let client = FakeConnectionClient()
        let model = model(client)
        await model.connect()
        XCTAssertNil(model.projects)
        await model.loadProjects()
        XCTAssertEqual(model.projects?.first?.name, "example")
        XCTAssertNil(model.projects?.first?.containerCount)
        let page = await model.loadLogs(containerID: container.id)
        XCTAssertEqual(page?.logs.count, 0)
        XCTAssertEqual(page?.total, 0)
        XCTAssertTrue(model.connected)
        await model.disconnect()
        XCTAssertNil(model.projects)
        let disconnectedPage = await model.loadLogs(containerID: container.id)
        XCTAssertNil(disconnectedPage)
    }

    func testReadOnlyFailureClearsSessionAndOldResults() async {
        for failure in [FakeConnectionClient.Failure.projects, .logs] {
            let client = FakeConnectionClient()
            let model = model(client)
            await model.connect()
            await model.loadProjects()
            await client.setFailure(failure)
            if failure == .projects { await model.loadProjects() }
            else {
                let page = await model.loadLogs(containerID: container.id)
                XCTAssertNil(page)
            }
            XCTAssertFalse(model.connected)
            XCTAssertNil(model.projects)
            XCTAssertFalse(model.busy)
        }
    }

    func testContainerLogsUseTheSelectedIDAndReturnOnlyThatContainersPage() async {
        let worker = ManagedContainer(id: "worker-id", name: "background-worker", image: "worker:1", state: "exited")
        let firstLog = ContainerLogEntry(created: "time", stream: "stdout", text: "服务 READY")
        let secondLog = ContainerLogEntry(created: "time", stream: "stderr", text: "Worker failed")
        let client = FakeConnectionClient(containerRows: [container, worker],
                                          logEntries: [container.name: [firstLog], worker.name: [secondLog]])
        let model = model(client)
        await model.connect()

        let workerPage = await model.loadLogs(containerID: worker.id)
        let firstPage = await model.loadLogs(containerID: container.id)
        XCTAssertEqual(workerPage?.logs, [secondLog])
        XCTAssertEqual(firstPage?.logs, [firstLog])
        let requests = await client.logRequests
        XCTAssertEqual(requests.map(\.name), [worker.name, container.name])
        XCTAssertEqual(requests.map(\.offset), [0, 0])
        XCTAssertEqual(requests.map(\.limit), [50, 50])
    }

    func testContainerLogSearchMatchesEnglishAndChineseWithinTheDisplayedText() {
        let text = "服务 READY " + String(repeating: "x", count: 2_000) + " HIDDEN"
        let entry = ContainerLogEntry(created: "time", stream: "stderr", text: text)
        XCTAssertTrue(entry.matchesLogText(" ready "))
        XCTAssertTrue(entry.matchesLogText("服务"))
        XCTAssertTrue(entry.matchesLogText("  "))
        XCTAssertFalse(entry.matchesLogText("stderr"))
        XCTAssertFalse(entry.matchesLogText("hidden"))
        XCTAssertEqual(entry.displayedText.count, 2_000)
    }

    func testLogExportUsesVisibleSearchAndStreamOrder() {
        let visibleText = "服务 READY " + String(repeating: "字", count: ContainerLogEntry.displayedTextLimit - "服务 READY ".count)
        let entries = [
            ContainerLogEntry(created: "new", stream: "stderr", text: visibleText + "HIDDEN"),
            ContainerLogEntry(created: "middle", stream: "stdout", text: "READY"),
            ContainerLogEntry(created: "old", stream: "STDERR", text: "ready"),
            ContainerLogEntry(created: "older", stream: "stderr", text: "waiting")
        ]
        var history = ContainerLogHistory()
        history.merge(ContainerLogResult(logs: entries, total: 8), offset: 0)

        let indices = history.visibleIndices(searchText: " ready ", streamFilter: .stderr)
        XCTAssertEqual(indices, [0, 2])
        let export = ContainerLogExport(entries: indices.map { history.entries[$0] }, includesMetadata: true)
        XCTAssertEqual(export.data, Data("new · stderr  \(visibleText)\nold · STDERR  ready\n".utf8))
        XCTAssertTrue(history.visibleIndices(searchText: "HIDDEN", streamFilter: .all).isEmpty)
    }

    func testLiveLogExportFreezesNewestFirstTextWithEmptyRows() {
        var history = ContainerLogHistory(isLive: true)
        history.appendLiveLines(["初始", "", "新增"])
        let indices = history.visibleIndices(searchText: "", streamFilter: .all)
        XCTAssertEqual(indices, [2, 1, 0])
        let export = ContainerLogExport(entries: indices.map { history.entries[$0] }, includesMetadata: false)

        history.appendLiveLines(["后来"])
        XCTAssertEqual(export.data, Data("新增\n（空日志行）\n初始\n".utf8))
    }

    func testLogPaginationUsesRawOffsetAndBoundsRequests() async {
        let entry = ContainerLogEntry(created: "time", stream: "stdout", text: "log")
        let client = FakeConnectionClient(logEntries: [container.name: Array(repeating: entry, count: 501)])
        let model = model(client)
        await model.connect()

        let first = await model.loadLogs(containerID: container.id, offset: 0)
        let last = await model.loadLogs(containerID: container.id, offset: 499)
        let negative = await model.loadLogs(containerID: container.id, offset: -1)
        let capped = await model.loadLogs(containerID: container.id, offset: 500)

        XCTAssertEqual(first?.logs.count, 50)
        XCTAssertEqual(last?.logs.count, 1)
        XCTAssertNil(negative)
        XCTAssertNil(capped)
        let requests = await client.logRequests
        XCTAssertEqual(requests.map(\.offset), [0, 499])
        XCTAssertEqual(requests.map(\.limit), [50, 1])
    }

    func testLogHistoryAppendsPreservesIdenticalLinesAndResetsOnRefresh() {
        let recent = ContainerLogEntry(created: "new", stream: "stdout", text: "ready")
        let older = ContainerLogEntry(created: "old", stream: "stderr", text: "服务错误")
        var history = ContainerLogHistory()
        history.merge(ContainerLogResult(logs: [recent, older], total: 8), offset: 0)
        history.merge(ContainerLogResult(logs: [older], total: 8), offset: 3)
        XCTAssertEqual(history.entries, [recent, older])
        XCTAssertTrue(history.hasOlder)

        history.merge(ContainerLogResult(logs: [older], total: 8), offset: 2)
        let matches = history.entries.filter {
            ContainerLogStreamFilter.stderr.includes($0.stream) && $0.matchesLogText("错误")
        }
        XCTAssertEqual(matches, [older, older])
        history.merge(ContainerLogResult(logs: [], total: 8), offset: 3)
        XCTAssertFalse(history.hasOlder)

        history.merge(ContainerLogResult(logs: [recent], total: 3), offset: 0)
        XCTAssertEqual(history.entries, [recent])
        XCTAssertTrue(history.hasOlder)
        XCTAssertTrue(ContainerLogStreamFilter.stdout.includes("STDOUT"))
        XCTAssertTrue(ContainerLogStreamFilter.other.includes("vendor-stream"))
        XCTAssertFalse(ContainerLogStreamFilter.other.includes("stderr"))
    }

    func testUnknownContainerLogsNeverSendRequest() async {
        for vendor in NASVendor.allCases {
            let client = FakeConnectionClient()
            let model = model(client)
            model.vendor = vendor
            await model.connect()
            let page = await model.loadLogs(containerID: "missing-id")
            XCTAssertTrue(model.connected)
            XCTAssertNil(page)
            let counts = await client.counts()
            XCTAssertEqual(counts.logs, 0)
        }
    }

    func testFnOSLogSnapshotUsesContainerIDAndDoesNotRequestPages() async throws {
        let target = ManagedContainer(id: "fn-id", name: "worker", image: "worker:1", state: "exited")
        let lines = [
            ContainerLogEntry(created: "", stream: "", text: "started"),
            ContainerLogEntry(created: "", stream: "", text: "飞牛")
        ]
        let client = FakeConnectionClient(
            containerRows: [target], logSnapshot: ContainerLogResult(logs: lines, total: nil, isTruncated: true)
        )
        let model = model(client)
        model.vendor = .fnos
        await model.connect()

        let olderPage = await model.loadLogs(containerID: target.id, offset: 1)
        XCTAssertNil(olderPage)
        let result = await model.loadLogs(containerID: target.id)
        let snapshot = try XCTUnwrap(result)
        XCTAssertNil(snapshot.total)
        XCTAssertTrue(snapshot.isTruncated)
        XCTAssertEqual(snapshot.logs, lines)
        let requests = await client.logRequests
        XCTAssertEqual(requests.map(\.id), [target.id])
        XCTAssertEqual(requests.map(\.limit), [500])

        var history = ContainerLogHistory()
        history.merge(snapshot, offset: 0)
        XCTAssertFalse(history.hasOlder)
        XCTAssertEqual(history.entries.map(\.text), ["started", "飞牛"])
        history.merge(ContainerLogResult(logs: [lines[1]], total: nil), offset: 0)
        XCTAssertFalse(history.isTruncated)
        XCTAssertEqual(history.entries, [lines[1]])

        await client.setFailure(.logs)
        let failed = await model.loadLogs(containerID: target.id)
        XCTAssertNil(failed)
        XCTAssertTrue(model.connected)
        XCTAssertTrue(model.message?.contains("读取容器日志失败") == true)
    }

    func testAmbiguousContainerNamesAndIDsNeverSendLogRequests() async {
        let duplicateName = ManagedContainer(id: "another-id", name: container.name, image: "test:1", state: "running")
        let duplicateID = ManagedContainer(id: container.id, name: "another-name", image: "test:1", state: "running")
        for duplicate in [duplicateName, duplicateID] {
            let client = FakeConnectionClient(containerRows: [container, duplicate])
            let model = model(client)
            await model.connect()
            let page = await model.loadLogs(containerID: container.id)
            XCTAssertNil(page)
            XCTAssertTrue(model.connected)
            let requests = await client.logRequests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testLiveLogsUseCurrentFnOSSessionWithoutLockingOtherRequests() async throws {
        let client = FakeConnectionClient()
        let model = model(client)
        await model.connect()
        let synologySession = model.connectionID
        do {
            _ = try await model.followLogs(containerID: container.id, connectionID: synologySession)
            XCTFail("Expected Synology to reject the FnOS log stream")
        } catch ConnectionError.liveLogsUnavailable {}
        await model.disconnect()
        model.vendor = .fnos
        model.username = "tester"
        model.password = "temporary-password"
        await model.connect()
        do {
            _ = try await model.followLogs(containerID: container.id, connectionID: synologySession)
            XCTFail("Expected stale connection to be rejected")
        } catch ConnectionError.liveLogsUnavailable {}
        do {
            _ = try await model.followLogs(containerID: "unknown", connectionID: model.connectionID)
            XCTFail("Expected unknown container to be rejected")
        } catch ConnectionError.liveLogsUnavailable {}
        let events = try await model.followLogs(containerID: container.id, connectionID: model.connectionID)
        var iterator = events.makeAsyncIterator()
        guard case .connected? = try await iterator.next() else { return XCTFail("Expected connection event") }
        let details = await model.loadConfiguration(containerID: container.id)
        XCTAssertNotNil(details)
        let followedIDs = await client.followedIDs
        XCTAssertEqual(followedIDs, [container.id])
    }

    func testLiveLogHistoryKeepsRecentLinesAndStableIndices() {
        var history = ContainerLogHistory(isLive: true)
        history.appendLiveLines((0...500).map { "line \($0)" })
        XCTAssertEqual(history.entries.count, 500)
        XCTAssertEqual(history.firstEntryIndex, 1)
        XCTAssertEqual(history.entries.first?.text, "line 1")
        XCTAssertTrue(history.isTruncated)

        history.appendLiveLines(["新的日志", String(repeating: "x", count: 2020)])
        XCTAssertEqual(history.firstEntryIndex, 3)
        XCTAssertEqual(history.entries.filter { $0.matchesLogText("新的") }.count, 1)
        XCTAssertEqual(history.entries.last?.displayedText.count, 2000)
        XCTAssertEqual(history.entries.last?.text.count, 2001)
        XCTAssertFalse(history.hasOlder)

        history.merge(ContainerLogResult(logs: [], total: nil), offset: 0)
        XCTAssertFalse(history.isLive)
        XCTAssertEqual(history.firstEntryIndex, 0)
    }

    func testReadOnlyQueriesCannotOverlapPendingWrite() async {
        let started = AsyncStream<Void>.makeStream()
        let client = FakeConnectionClient(actionStarted: started.continuation)
        let model = model(client)
        await model.connect()
        let first = Task { await model.perform(.restart, container: container) }
        var events = started.stream.makeAsyncIterator()
        _ = await events.next()
        await model.loadProjects()
        _ = await model.loadLogs(containerID: container.id)
        _ = await model.loadConfiguration(containerID: container.id)
        await client.releaseAction()
        await first.value
        let counts = await client.counts()
        XCTAssertEqual(counts.projects, 0)
        XCTAssertEqual(counts.logs, 0)
        let inspections = await client.configurationRequests
        XCTAssertTrue(inspections.isEmpty)
    }

    func testConfigurationUsesOnlyCurrentContainerForBothVendors() async {
        let inspected = ManagedContainer(id: "worker-id", name: "background-worker", image: "worker:1", state: "exited")
        for vendor in NASVendor.allCases {
            let client = FakeConnectionClient(containerRows: [container, inspected])
            let model = model(client)
            model.vendor = vendor
            await model.connect()
            let missing = await model.loadConfiguration(containerID: "missing-id")
            XCTAssertNil(missing)
            let details = await model.loadConfiguration(containerID: inspected.id)
            XCTAssertEqual(details, ManagedContainerConfiguration(ports: [], mounts: nil))
            let inspections = await client.configurationRequests
            XCTAssertEqual(inspections, [inspected])
        }
    }

    func testUnavailableSynologyConfigurationKeepsSession() async {
        let client = FakeConnectionClient(failure: .configuration, containerRows: [container])
        let model = model(client)
        await model.connect()
        let details = await model.loadConfiguration(containerID: container.id)
        XCTAssertNil(details)
        XCTAssertTrue(model.connected)
        XCTAssertTrue(model.message?.contains("无法读取容器配置") == true)
    }
}

private actor FakeConnectionClient: ConnectionClient {
    enum Failure: Error { case login, list, write, projects, logs, configuration }
    private var failure: Failure?
    private var loginCount = 0
    private var logoutCount = 0
    private var projectCount = 0
    private(set) var containerActions: [(action: ContainerAction, container: ManagedContainer)] = []
    private(set) var configurationRequests: [ManagedContainer] = []
    private(set) var logRequests: [(id: String, name: String, offset: Int, limit: Int)] = []
    private(set) var followedIDs: [String] = []
    private(set) var deployments: [ComposeDeployment] = []
    private(set) var projectActions: [ComposeProjectAction] = []
    private var containerRows: [ManagedContainer]
    private let projectMemberIDs: Set<String>
    private let logEntries: [String: [ContainerLogEntry]]
    private let logSnapshot: ContainerLogResult?
    private let actionStarted: AsyncStream<Void>.Continuation?
    private var actionGate: CheckedContinuation<Void, Never>?

    init(failure: Failure? = nil, actionStarted: AsyncStream<Void>.Continuation? = nil,
         containerRows: [ManagedContainer] = [ManagedContainer(id: "test", name: "test", image: "test:1", state: "running")],
         logEntries: [String: [ContainerLogEntry]] = [:], logSnapshot: ContainerLogResult? = nil,
         projectMemberIDs: Set<String> = []) {
        self.failure = failure
        self.actionStarted = actionStarted
        self.containerRows = containerRows
        self.logEntries = logEntries
        self.logSnapshot = logSnapshot
        self.projectMemberIDs = projectMemberIDs
    }
    func setFailure(_ failure: Failure) { self.failure = failure }
    func login(username: String, password: String, otp: String?) async throws {
        loginCount += 1
        if failure == .login { throw Failure.login }
    }
    func containers() async throws -> [ManagedContainer] {
        if failure == .list { throw Failure.list }
        return containerRows
    }
    func perform(_ action: ContainerAction, on container: ManagedContainer) async throws {
        containerActions.append((action, container))
        if failure == .write { throw Failure.write }
        if let actionStarted {
            await withCheckedContinuation { gate in
                actionGate = gate
                actionStarted.yield(())
            }
        }
        if let index = containerRows.firstIndex(where: { $0.id == container.id }) {
            let row = containerRows[index]
            containerRows[index] = ManagedContainer(id: row.id, name: row.name, image: row.image,
                                                    state: action == .stop ? "exited" : "running",
                                                    startedAt: row.startedAt)
        }
    }
    func releaseAction() { actionGate?.resume(); actionGate = nil }
    func logout() async throws { logoutCount += 1 }
    func projectSummaries() async throws -> [ProjectSummary] {
        projectCount += 1
        if failure == .projects { throw Failure.projects }
        if !projectMemberIDs.isEmpty {
            let running = containerRows.count { projectMemberIDs.contains($0.id) && $0.state == "running" }
            let status = running == 0 ? "stopped" : running == projectMemberIDs.count ? "running" : "partial"
            return [ProjectSummary(name: "example", status: status, containerCount: projectMemberIDs.count,
                                   identity: .synology("project-id"))]
        }
        return [ProjectSummary(name: "example", status: "unknown-state", containerCount: nil)]
    }
    func projectContainers(for project: ProjectSummary) -> [ManagedContainer] {
        containerRows.filter { projectMemberIDs.contains($0.id) }
    }
    func performProject(_ action: ComposeProjectAction, on project: ProjectSummary) throws {
        projectActions.append(action)
        if failure == .write { throw Failure.write }
        containerRows = containerRows.map { row in
            guard projectMemberIDs.contains(row.id) else { return row }
            return ManagedContainer(id: row.id, name: row.name, image: row.image,
                                    state: action == .start ? "running" : "exited")
        }
    }
    func deployCompose(name: String, directory: String, yaml: String) async throws {
        deployments.append(try ComposeDeployment(name: name, directory: directory, yaml: yaml))
    }
    func configuration(for container: ManagedContainer) async throws -> ManagedContainerConfiguration {
        configurationRequests.append(container)
        if failure == .configuration { throw SynologyError.apiUnavailable("SYNO.Docker.Container") }
        return ManagedContainerConfiguration(ports: [], mounts: nil)
    }
    func logs(for container: ManagedContainer, offset: Int, limit: Int) async throws -> ContainerLogResult {
        logRequests.append((container.id, container.name, offset, limit))
        if failure == .logs { throw Failure.logs }
        if let logSnapshot { return logSnapshot }
        let logs = logEntries[container.name] ?? []
        return ContainerLogResult(logs: Array(logs.dropFirst(offset).prefix(limit)), total: logs.count)
    }
    func counts() -> (logins: Int, actions: Int, logouts: Int, projects: Int, logs: Int) {
        (loginCount, containerActions.count, logoutCount, projectCount, logRequests.count)
    }
    func liveLogs(containerID: String) -> AsyncThrowingStream<FnOSLiveLogEvent, Error> {
        followedIDs.append(containerID)
        return AsyncThrowingStream { continuation in
            continuation.yield(.connected)
            continuation.finish()
        }
    }
}

@MainActor
private final class MemoryCredentialStore: CredentialStore {
    var records: [SavedCredentials]
    var record: SavedCredentials? { records.first }
    var failSave = false
    var failDelete = false
    var failLoad = false
    init(record: SavedCredentials? = nil) { records = record.map { [$0] } ?? [] }
    func load() throws -> [SavedCredentials] {
        if failLoad { throw CredentialStoreError.invalidRecord }
        return records
    }
    func save(_ credentials: [SavedCredentials]) throws {
        if failSave { throw CredentialStoreError.status(errSecInteractionNotAllowed) }
        records = credentials
    }
    func delete() throws {
        if failDelete { throw CredentialStoreError.status(errSecInteractionNotAllowed) }
        records = []
    }
}

extension ConnectionLifecycleTests {
    private var savedLogin: SavedCredentials {
        SavedCredentials(vendor: .synology, address: "https://nas.local:5001", allowHTTP: false,
                         username: "tester", password: "temporary-password")
    }

    func testFNConnectUsesCanonicalHTTPSAndRemembersOnlyAfterFirstContainerList() async {
        for listFails in [true, false] {
            let client = FakeConnectionClient(failure: listFails ? .list : nil)
            let store = MemoryCredentialStore()
            var factoryCalls = 0
            let model = ConnectionModel(credentialStore: store, makeClient: { vendor, endpoint, allowHTTP in
                factoryCalls += 1
                XCTAssertEqual(vendor, .fnos)
                XCTAssertEqual(endpoint.absoluteString, "https://demo-nas.fnos.net")
                XCTAssertFalse(allowHTTP)
                return client
            })
            model.vendor = .fnos
            model.connectionMode = .fnConnect
            model.address = "http://other.example:5666"
            model.allowHTTP = true
            model.fnID = " Demo-NAS "
            model.username = savedLogin.username
            model.password = savedLogin.password
            model.otp = "123456"
            model.setRememberCredentials(true)
            await model.connect()
            let counts = await client.counts()
            XCTAssertEqual(factoryCalls, 1)
            XCTAssertEqual(counts.logins, 1)
            if listFails {
                XCTAssertFalse(model.connected)
                XCTAssertNil(store.record)
                XCTAssertEqual(counts.logouts, 1)
                continue
            }
            XCTAssertTrue(model.connected)
            XCTAssertEqual(model.activeVendor, .fnos)
            XCTAssertEqual(model.activeAddress, "https://demo-nas.fnos.net")
            XCTAssertEqual(model.containers.map(\.id), ["test"])
            XCTAssertEqual(store.record?.fnID, "demo-nas")
            XCTAssertEqual(store.record?.address, "https://demo-nas.fnos.net")
            XCTAssertEqual(store.record?.allowHTTP, false)
            await model.disconnect()
            XCTAssertFalse(model.connected)
            XCTAssertEqual(model.connectionMode, .fnConnect)
            XCTAssertEqual(model.fnID, "demo-nas")
            XCTAssertEqual(model.password, savedLogin.password)
            XCTAssertTrue(model.otp.isEmpty)
        }
    }

    func testFNConnectRejectsInjectedOriginBeforeCreatingClient() async {
        let client = FakeConnectionClient()
        let store = MemoryCredentialStore()
        let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in
            XCTFail("Invalid FN ID must not create a client.")
            return client
        })
        model.vendor = .fnos
        model.connectionMode = .fnConnect
        model.fnID = "nas@evil.example"
        model.username = savedLogin.username
        model.password = savedLogin.password
        model.setRememberCredentials(true)
        await model.connect()
        let counts = await client.counts()
        XCTAssertEqual(counts.logins, 0)
        XCTAssertEqual(counts.logouts, 0)
        XCTAssertFalse(model.connected)
        XCTAssertNil(store.record)
    }

    func testChangingFNIDOrConnectionModeClearsPasswordAndOTP() {
        let model = ConnectionModel(credentialStore: MemoryCredentialStore())
        model.vendor = .fnos
        model.connectionMode = .fnConnect
        model.fnID = "first-nas"
        model.password = savedLogin.password
        model.otp = "123456"
        model.fnID = "second-nas"
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)

        model.password = savedLogin.password
        model.otp = "123456"
        model.connectionMode = .direct
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)
    }

    func testQuickConnectResolvesEachLoginAndRemembersOnlyAfterFirstContainerList() async throws {
        let firstRoute = try XCTUnwrap(URL(string: "https://relay-one.quickconnect.to"))
        let secondRoute = try XCTUnwrap(URL(string: "https://relay-two.quickconnect.to"))
        for failure: FakeConnectionClient.Failure? in [.login, .list, nil] {
            let client = FakeConnectionClient(failure: failure)
            let store = MemoryCredentialStore()
            var resolvedIDs: [String] = []
            let model = ConnectionModel(credentialStore: store, makeQuickConnectClient: { id in
                resolvedIDs.append(id)
                return (resolvedIDs.count == 1 ? firstRoute : secondRoute, client)
            }, makeClient: { _, _, _ in
                XCTFail("QuickConnect must use its resolved client.")
                return client
            })
            model.connectionMode = .quickConnect
            model.address = "http://unrelated.example:5000"
            model.allowHTTP = true
            model.quickConnectID = " Demo-NAS "
            model.username = savedLogin.username
            model.password = savedLogin.password
            model.otp = "123456"
            model.setRememberCredentials(true)

            await model.connect()
            let initialCounts = await client.counts()
            XCTAssertEqual(resolvedIDs, ["demo-nas"])
            XCTAssertEqual(initialCounts.logins, 1)
            if failure != nil {
                XCTAssertFalse(model.connected)
                XCTAssertNil(store.record)
                continue
            }

            XCTAssertTrue(model.connected)
            XCTAssertEqual(model.activeVendor, .synology)
            XCTAssertEqual(model.activeAddress, firstRoute.absoluteString)
            XCTAssertEqual(model.containers.map(\.id), ["test"])
            XCTAssertEqual(store.record?.quickConnectID, "demo-nas")
            XCTAssertEqual(store.record?.address, "")
            XCTAssertEqual(store.record?.allowHTTP, false)
            XCTAssertNil(store.record?.fnID)

            await model.disconnect()
            XCTAssertEqual(model.connectionMode, .quickConnect)
            XCTAssertEqual(model.quickConnectID, "demo-nas")
            XCTAssertEqual(model.password, savedLogin.password)
            XCTAssertTrue(model.otp.isEmpty)
            XCTAssertEqual(resolvedIDs, ["demo-nas"])
            await model.connect()
            let reconnectCounts = await client.counts()
            XCTAssertTrue(model.connected)
            XCTAssertEqual(model.activeAddress, secondRoute.absoluteString)
            XCTAssertEqual(resolvedIDs, ["demo-nas", "demo-nas"])
            XCTAssertEqual(reconnectCounts.logins, 2)
            await model.disconnect()
        }
    }

    func testQuickConnectRejectsInvalidIDOrWrongVendorBeforeResolving() async throws {
        let unexpectedRoute = try XCTUnwrap(URL(string: "https://relay.quickconnect.to"))
        for (vendor, id) in [(NASVendor.synology, "nas@other.example"), (.fnos, "valid-nas")] {
            let client = FakeConnectionClient()
            let store = MemoryCredentialStore()
            let model = ConnectionModel(credentialStore: store, makeQuickConnectClient: { _ in
                XCTFail("Invalid QuickConnect input must never resolve a route.")
                return (unexpectedRoute, client)
            }, makeClient: { _, _, _ in
                XCTFail("Invalid QuickConnect input must never fall back to direct login.")
                return client
            })
            model.vendor = vendor
            model.connectionMode = .quickConnect
            model.quickConnectID = id
            model.username = savedLogin.username
            model.password = savedLogin.password
            model.setRememberCredentials(true)
            await model.connect()
            let counts = await client.counts()
            XCTAssertFalse(model.connected)
            XCTAssertEqual(counts.logins, 0)
            XCTAssertNil(store.record)
        }
    }

    func testChangingQuickConnectIDOrConnectionModeClearsPasswordAndOTP() {
        let model = ConnectionModel(credentialStore: MemoryCredentialStore())
        model.connectionMode = .quickConnect
        model.quickConnectID = "first-nas"
        model.password = savedLogin.password
        model.otp = "123456"
        model.quickConnectID = "second-nas"
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)

        model.password = savedLogin.password
        model.otp = "123456"
        model.connectionMode = .direct
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)
    }

    func testSavedLoginWithoutFNIDStillRestoresDirectMode() throws {
        let legacyJSON = #"{"vendor":"群晖","address":"https://nas.local:5001","allowHTTP":false,"username":"tester","password":"temporary-password"}"#
        let legacy = try JSONDecoder().decode(SavedCredentials.self, from: Data(legacyJSON.utf8))
        let model = ConnectionModel(credentialStore: MemoryCredentialStore(record: legacy))
        XCTAssertNil(legacy.fnID)
        XCTAssertNil(legacy.quickConnectID)
        XCTAssertEqual(model.connectionMode, .direct)
        XCTAssertEqual(model.address, savedLogin.address)
        XCTAssertEqual(model.password, savedLogin.password)
        XCTAssertFalse(model.connected)
    }

    func testRestoreRememberedLoginDoesNotConnectAndClearsPasswordOnDestinationChange() async {
        let store = MemoryCredentialStore(record: savedLogin)
        let client = FakeConnectionClient()
        let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in client })
        XCTAssertEqual(model.password, savedLogin.password)
        XCTAssertTrue(model.rememberCredentials)
        XCTAssertTrue(model.hasSavedCredentials)
        XCTAssertFalse(model.connected)
        XCTAssertTrue(model.otp.isEmpty)
        let counts = await client.counts()
        XCTAssertEqual(counts.logins, 0)
        model.vendor = .fnos
        XCTAssertTrue(model.password.isEmpty)
        model.restoreSavedCredentials()
        model.address = "https://other.local:5667"
        XCTAssertTrue(model.password.isEmpty)
        model.restoreSavedCredentials()
        model.username = "another-user"
        XCTAssertTrue(model.password.isEmpty)
    }

    func testRememberSavesOnlyAfterSuccessfulLoginAndListWithoutOTP() async throws {
        for failure in [FakeConnectionClient.Failure.login, .list] {
            let store = MemoryCredentialStore()
            let client = FakeConnectionClient(failure: failure)
            let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in client })
            model.address = savedLogin.address
            model.username = savedLogin.username
            model.password = savedLogin.password
            model.setRememberCredentials(true)
            await model.connect()
            XCTAssertNil(store.record)
        }
        let store = MemoryCredentialStore()
        let client = FakeConnectionClient()
        let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in client })
        model.address = savedLogin.address
        model.username = savedLogin.username
        model.password = savedLogin.password
        model.otp = "123456"
        model.setRememberCredentials(true)
        await model.connect()
        XCTAssertEqual(store.record, savedLogin)
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.otp.isEmpty)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.record)) as? [String: Any]
        XCTAssertNil(encoded?["otp"])
        await model.disconnect()
        XCTAssertEqual(model.password, savedLogin.password)
        XCTAssertEqual(model.username, savedLogin.username)
        XCTAssertFalse(model.connected)
        model.forgetCredentials()
        XCTAssertNil(store.record)
        XCTAssertFalse(model.rememberCredentials)
        XCTAssertTrue(model.username.isEmpty)
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.address.isEmpty)
    }

    func testDisablingRememberDeletesImmediatelyAndFailureIsReported() {
        let store = MemoryCredentialStore(record: savedLogin)
        let model = ConnectionModel(credentialStore: store)
        store.failDelete = true
        model.setRememberCredentials(false)
        XCTAssertTrue(model.rememberCredentials)
        XCTAssertNotNil(store.record)
        XCTAssertTrue(model.message?.contains("删除失败") == true)
        store.failDelete = false
        model.setRememberCredentials(false)
        XCTAssertFalse(model.rememberCredentials)
        XCTAssertFalse(model.hasSavedCredentials)
        XCTAssertNil(store.record)
        XCTAssertTrue(model.password.isEmpty)
    }

    func testSaveFailureDoesNotClaimRememberedOrBreakWorkingConnection() async {
        let store = MemoryCredentialStore()
        store.failSave = true
        let client = FakeConnectionClient()
        let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in client })
        model.address = savedLogin.address
        model.username = savedLogin.username
        model.password = savedLogin.password
        model.setRememberCredentials(true)
        await model.connect()
        XCTAssertTrue(model.connected)
        XCTAssertFalse(model.hasSavedCredentials)
        XCTAssertNil(store.record)
        XCTAssertTrue(model.message?.contains("未能保存") == true)
    }

    func testLoadAndForgetFailuresAreExplicitAndClearSensitiveInputs() {
        let store = MemoryCredentialStore(record: savedLogin)
        store.failLoad = true
        let model = ConnectionModel(credentialStore: store)
        XCTAssertTrue(model.message?.contains("无法恢复") == true)
        XCTAssertTrue(model.password.isEmpty)
        store.failLoad = false
        model.restoreSavedCredentials()
        store.failDelete = true
        model.forgetCredentials()
        XCTAssertTrue(model.message?.contains("删除失败") == true)
        XCTAssertNotNil(store.record)
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertTrue(model.username.isEmpty)
    }

    func testRealKeychainUsesIsolatedDeviceOnlyRecordAndSupportsUpdateDelete() throws {
        let service = "net.qcdocker.tests.credentials." + UUID().uuidString
        let store = KeychainCredentialStore(service: service)
        defer { try? store.delete() }
        XCTAssertTrue(try store.load().isEmpty)
        let legacy: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrService as String: service,
                                     kSecAttrAccount as String: "last-successful-login",
                                     kSecAttrSynchronizable as String: false,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                     kSecValueData as String: try JSONEncoder().encode(savedLogin)]
        XCTAssertEqual(SecItemAdd(legacy as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(try store.load(), [savedLogin])
        let updated = SavedCredentials(vendor: .fnos, address: "http://nas.local:5666", allowHTTP: true,
                                       username: "different", password: "different-password")
        try store.save([updated, savedLogin])
        XCTAssertEqual(try store.load(), [updated, savedLogin])
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecReturnAttributes as String: true,
                                   kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
        try store.delete()
        XCTAssertTrue(try store.load().isEmpty)
        try store.delete()
    }

    func testSavedConnectionsSwitchOnlyAfterLoginAndListSucceed() async throws {
        let store = MemoryCredentialStore(record: savedLogin)
        let second = SavedCredentials(vendor: .fnos, address: "https://other.local:5667", allowHTTP: false,
                                      username: "other-user", password: "other-password")
        store.records.append(second)
        let original = FakeConnectionClient()
        let worker = ManagedContainer(id: "other", name: "other", image: "test:1", state: "running")
        let replacement = FakeConnectionClient(containerRows: [worker])
        let failure = FakeConnectionClient(failure: .list)
        var failSwitch = true
        let model = ConnectionModel(credentialStore: store, makeClient: { vendor, _, _ in
            vendor == .synology ? original : failSwitch ? failure : replacement
        })
        await model.connect()
        await model.loadProjects()
        let previous = model.connectionID
        let otherID = try XCTUnwrap(model.savedConnections.first { $0.vendor == .fnos }?.id)

        let failed = await model.switchToSavedConnection(otherID)
        XCTAssertFalse(failed)
        XCTAssertTrue(model.connected)
        XCTAssertEqual(model.connectionID, previous)
        XCTAssertEqual(model.containers, [container])
        XCTAssertNotNil(model.projects)
        XCTAssertEqual(store.records, [savedLogin, second])
        XCTAssertTrue(model.password.isEmpty)
        let priorCounts = await original.counts()
        let failedCounts = await failure.counts()
        XCTAssertEqual(priorCounts.logouts, 0)
        XCTAssertEqual(failedCounts.logouts, 1)

        failSwitch = false
        let switched = await model.switchToSavedConnection(otherID)
        XCTAssertTrue(switched)
        XCTAssertNotEqual(model.connectionID, previous)
        XCTAssertEqual(model.activeSavedConnectionID, otherID)
        XCTAssertEqual(model.containers, [worker])
        XCTAssertNil(model.projects)
        XCTAssertEqual(store.records, [second, savedLogin])
        let oldCounts = await original.counts()
        XCTAssertEqual(oldCounts.logouts, 1)
        model.removeSavedConnection(otherID)
        XCTAssertNil(model.activeSavedConnectionID)
        XCTAssertEqual(store.records, [savedLogin])
        XCTAssertTrue(model.connected)
    }

    func testAddConnectionOptInAndCanonicalHistoryIdentity() async throws {
        let store = MemoryCredentialStore(record: savedLogin)
        let model = ConnectionModel(credentialStore: store, makeClient: { _, _, _ in FakeConnectionClient() })
        await model.connect()
        model.prepareNewConnection()
        XCTAssertTrue(model.connected)
        XCTAssertTrue(model.password.isEmpty)
        XCTAssertFalse(model.rememberCredentialsForLogin)
        XCTAssertTrue(model.hasSavedCredentials)
        model.address = "https://NAS.LOCAL:5001/"
        model.username = savedLogin.username
        model.password = "new-password"
        model.setRememberCredentialsForLogin(true)
        await model.connect()
        XCTAssertEqual(model.savedConnections.count, 1)
        XCTAssertEqual(model.savedConnections.first?.destination, savedLogin.address)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.record?.password, "new-password")

        model.prepareNewConnection()
        model.address = savedLogin.address
        model.username = "other-user"
        model.password = "other-password"
        await model.connect()
        XCTAssertTrue(model.connected)
        XCTAssertNil(model.activeSavedConnectionID)
        XCTAssertEqual(store.records.count, 1)

        model.prepareNewConnection()
        model.address = savedLogin.address
        model.username = "other-user"
        model.password = "other-password"
        model.setRememberCredentialsForLogin(true)
        await model.connect()
        XCTAssertEqual(model.savedConnections.map(\.username), ["other-user", savedLogin.username])
    }
}


final class ContainerPresentationTests: XCTestCase {
    func testFiltersKeepUnknownStatesAndMatchNameOrImage() {
        func container(_ state: String) -> ManagedContainer {
            ManagedContainer(id: "one", name: "Probe", image: "BusyBox:latest", state: state)
        }
        XCTAssertTrue(ContainerStatusFilter.running.matches(container("RUNNING"), searchText: " probe "))
        XCTAssertTrue(ContainerStatusFilter.all.matches(container("created"), searchText: "busybox"))
        XCTAssertTrue(ContainerStatusFilter.stopped.includes("exited"))
        XCTAssertTrue(ContainerStatusFilter.stopped.includes("stopped"))
        XCTAssertFalse(ContainerStatusFilter.stopped.includes("created"))
        XCTAssertFalse(ContainerStatusFilter.stopped.matches(container("running"), searchText: "Probe"))
        XCTAssertTrue(ContainerStatusFilter.all.matches(container("future-status"), searchText: ""))
        XCTAssertFalse(ContainerStatusFilter.running.includes("future-status"))
        XCTAssertTrue(ContainerStatusFilter.attention.includes("ERROR"))
        XCTAssertFalse(ContainerStatusFilter.attention.includes("created"))
        XCTAssertFalse(ContainerStatusFilter.all.matches(container("running"), searchText: "not-present"))
    }
}

@MainActor
final class ImagePullWorkflowTests: XCTestCase {
    func testPullPollsAndConfirmsExactLocalTagWithoutReplayingOrRefreshingTerminalTask() async throws {
        let transport = ImagePullTestTransport()
        let endpoint = try XCTUnwrap(URL(string: "https://nas.example"))
        let client = SynologyClient(endpoint: endpoint, transport: { try await transport.send($0) })
        let model = ConnectionModel(credentialStore: MemoryCredentialStore(), makeClient: { _, _, _ in client })
        model.address = endpoint.absoluteString
        model.username = "test-user"
        model.password = "test-password"
        await model.connect()
        XCTAssertTrue(model.connected)

        await model.pullImage(repository: "not a repository", tag: "latest")
        XCTAssertTrue(model.connected)
        XCTAssertNil(model.imagePullTask)

        await model.pullImage(repository: "alpine", tag: "3.20")
        XCTAssertEqual(model.imagePullTask?.state, .queued)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while model.isPollingImagePull && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(model.imagePullTask?.state, .installed)
        XCTAssertEqual(model.images?.first?.repoTags, ["alpine:3.20"])

        await model.refreshImagePullTask()
        let imageMethods = await transport.imageMethods
        XCTAssertEqual(imageMethods, ["pull_start", "pull_status", "list"])
        XCTAssertTrue(model.connected)
        await model.disconnect()
    }
}

private actor ImagePullTestTransport {
    private(set) var imageMethods: [String] = []

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let query = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        var form = URLComponents()
        form.percentEncodedQuery = query
        let method = form.queryItems?.first { $0.name == "method" }?.value
        let api = form.queryItems?.first { $0.name == "api" }?.value
        if api == "SYNO.Docker.Image", let method { imageMethods.append(method) }
        let response: String
        switch (api, method) {
        case ("SYNO.API.Info", "query"):
            response = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Docker.Container":{"path":"container.cgi","minVersion":1,"maxVersion":1},"SYNO.Docker.Image":{"path":"image.cgi","minVersion":1,"maxVersion":1}}}"#
        case ("SYNO.API.Auth", "login"):
            response = #"{"success":true,"data":{"sid":"test-session"}}"#
        case ("SYNO.API.Auth", "logout"):
            response = #"{"success":true}"#
        case ("SYNO.Docker.Container", "list"):
            response = #"{"success":true,"data":{"containers":[]}}"#
        case ("SYNO.Docker.Image", "pull_start"):
            response = #"{"success":true,"data":{"task_id":"test-pull"}}"#
        case ("SYNO.Docker.Image", "pull_status"):
            response = #"{"success":true,"data":{"finished":true}}"#
        case ("SYNO.Docker.Image", "list"):
            response = #"{"success":true,"data":{"images":[{"id":"sha256:test","repository":"alpine","tags":["3.20"]}]}}"#
        default:
            throw URLError(.badServerResponse)
        }
        return (Data(response.utf8), try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}
