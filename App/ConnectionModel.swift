import Foundation
import Observation
import Security
import QCCore
import SynologyKit
import FnOSKit

enum NASVendor: String, CaseIterable, Sendable, Codable { case synology = "群晖", fnos = "飞牛" }
enum NASConnectionMode: Hashable { case direct, fnConnect, quickConnect }

protocol ConnectionClient: AnyObject, Sendable {
    func login(username: String, password: String, otp: String?) async throws
    func containers() async throws -> [ManagedContainer]
    func perform(_ action: ContainerAction, on container: ManagedContainer) async throws
    func logout() async throws
    func projectSummaries() async throws -> [ProjectSummary]
    func projectContainers(for project: ProjectSummary) async throws -> [ManagedContainer]
    func performProject(_ action: ComposeProjectAction, on project: ProjectSummary) async throws
    func deployCompose(name: String, directory: String, yaml: String) async throws
    func configuration(for container: ManagedContainer) async throws -> ManagedContainerConfiguration
    func logs(for container: ManagedContainer, offset: Int, limit: Int) async throws -> ContainerLogResult
    func liveLogs(containerID: String) async throws -> AsyncThrowingStream<FnOSLiveLogEvent, Error>
}

extension ConnectionClient {
    func deployCompose(name: String, directory: String, yaml: String) async throws {
        throw ConnectionError.composeUnavailable
    }
}

struct ContainerLogResult: Sendable {
    let logs: [ContainerLogEntry]
    let total: Int?
    var isTruncated = false
}

struct ProjectSummary: Sendable, Equatable {
    enum Identity: Hashable, Sendable {
        case synology(String)
        case fnos(String)
    }

    let name: String
    let status: String
    let containerCount: Int?
    var identity: Identity? = nil

    func matches(_ other: Self) -> Bool {
        guard let identity else { return self == other }
        return identity == other.identity && name == other.name
    }
}

struct ManagedImage: Sendable, Equatable {
    let id: String
    let repoTags: [String]
    let sizeBytes: Int64?
    /// Raw server value until the NAS timestamp unit is verified.
    let createdAt: String?
}

struct ImageSearchRepository: Sendable, Equatable {
    let slug: String
    let description: String?
    let stars: Int?
    let pulls: String?
}

struct ImageSearchPage: Sendable, Equatable {
    let total: Int
    let repositories: [ImageSearchRepository]
}

struct ImagePullTask: Sendable, Equatable {
    enum State: Sendable {
        case queued, downloading, installed, failed, unknown

        var isTerminal: Bool { self == .installed || self == .failed }
        var canPoll: Bool { self == .queued || self == .downloading }
    }
    let reference: String
    let taskID: String?
    let state: State
    let message: String?
}

extension SynologyClient: ConnectionClient {
    func projectSummaries() async throws -> [ProjectSummary] {
        try await projects().map { ProjectSummary(name: $0.name, status: $0.status, containerCount: $0.containerIds?.count,
                                                  identity: .synology($0.id)) }
    }
    func projectContainers(for project: ProjectSummary) async throws -> [ManagedContainer] {
        guard case .synology(let id) = project.identity else { throw ConnectionError.projectUnavailable }
        return try await projectContainers(id: id, name: project.name)
    }
    func performProject(_ action: ComposeProjectAction, on project: ProjectSummary) async throws {
        guard case .synology(let id) = project.identity else { throw ConnectionError.projectUnavailable }
        try await performProject(action, id: id, name: project.name)
    }
    func configuration(for container: ManagedContainer) async throws -> ManagedContainerConfiguration {
        try await configuration(containerName: container.name)
    }
    func logs(for container: ManagedContainer, offset: Int, limit: Int) async throws -> ContainerLogResult {
        let page = try await logs(containerName: container.name, offset: offset, limit: limit)
        return ContainerLogResult(logs: page.logs, total: page.total)
    }
    func liveLogs(containerID: String) throws -> AsyncThrowingStream<FnOSLiveLogEvent, Error> {
        throw ConnectionError.liveLogsUnavailable
    }
}
extension FnOSClient: ConnectionClient {
    func projectSummaries() async throws -> [ProjectSummary] {
        try await projects().map { ProjectSummary(name: $0.name, status: $0.status, containerCount: $0.totalContainers,
                                                  identity: $0.configFile.map(ProjectSummary.Identity.fnos)) }
    }
    func projectContainers(for project: ProjectSummary) async throws -> [ManagedContainer] {
        guard case .fnos(let configFile) = project.identity else { throw ConnectionError.projectUnavailable }
        return try await projectContainers(name: project.name, configFile: configFile)
    }
    func performProject(_ action: ComposeProjectAction, on project: ProjectSummary) async throws {
        guard case .fnos(let configFile) = project.identity else { throw ConnectionError.projectUnavailable }
        try await performProject(action, name: project.name, configFile: configFile)
    }
    func configuration(for container: ManagedContainer) async throws -> ManagedContainerConfiguration {
        try await configuration(containerID: container.id)
    }
    func logs(for container: ManagedContainer, offset: Int, limit: Int) async throws -> ContainerLogResult {
        let snapshot = try await logs(containerID: container.id)
        return ContainerLogResult(
            logs: snapshot.lines.map { ContainerLogEntry(created: "", stream: "", text: $0) },
            total: nil, isTruncated: snapshot.isTruncated
        )
    }
    func liveLogs(containerID: String) throws -> AsyncThrowingStream<FnOSLiveLogEvent, Error> {
        try followLogs(containerID: containerID)
    }
}

@MainActor @Observable
final class ConnectionModel {
    static let recentLogLimit = 50
    static let logHistoryLimit = 500

    var vendor = NASVendor.synology {
        didSet {
            if vendor != oldValue {
                connectionMode = .direct
                password = ""
                otp = ""
            }
        }
    }
    var connectionMode = NASConnectionMode.direct {
        didSet { if connectionMode != oldValue { password = ""; otp = "" } }
    }
    var fnID = "" {
        didSet { if fnID != oldValue { password = ""; otp = "" } }
    }
    var quickConnectID = "" {
        didSet { if quickConnectID != oldValue { password = ""; otp = "" } }
    }
    var address = "" {
        didSet { if address != oldValue { password = ""; otp = "" } }
    }
    var username = "" {
        didSet { if username != oldValue { password = ""; otp = "" } }
    }
    var password = ""
    var otp = ""
    var allowHTTP = false
    private(set) var rememberCredentials = false
    private(set) var savedConnections: [SavedConnection] = []
    var hasSavedCredentials: Bool { !savedConnections.isEmpty }
    var rememberCredentialsForLogin: Bool { loginRememberOverride ?? rememberCredentials }
    var activeSavedConnectionID: SavedConnection.ID? {
        savedConnections.first { $0.id == activeConnectionIdentity }?.id
    }
    private(set) var connected = false
    private(set) var connectionID = UUID()
    private(set) var busy = false
    private(set) var containers: [ManagedContainer] = []
    private(set) var images: [ManagedImage]?
    private(set) var imagePullTask: ImagePullTask?
    private(set) var projects: [ProjectSummary]?
    private(set) var message: String?
    private(set) var activeVendor: NASVendor?
    private(set) var activeAddress: String?
    private(set) var containersUpdatedAt: Date?
    /// Hide the last result once the user has read it.
    func dismissMessage() { message = nil }
    var isImagePullPending: Bool { imagePullTask?.state.isTerminal == false }
    var isPollingImagePull: Bool { imagePullPolling != nil && imagePullTask?.state.canPoll == true }
    private var client: (any ConnectionClient)?
    private var activeConnectionIdentity: SavedConnection.ID?
    private var preparedSavedConnectionID: SavedConnection.ID?
    private var loginRememberOverride: Bool?
    private var preparingReplacement = false
    private var fnosPullRequest: FnOSImagePullRequest?
    private var imagePullPolling: Task<Void, Never>?
    private let credentialStore: any CredentialStore
    private let makeQuickConnectClient: (String) async throws -> (URL, any ConnectionClient)
    private let makeClient: (NASVendor, URL, Bool) -> any ConnectionClient

    init(credentialStore: any CredentialStore = KeychainCredentialStore(),
         makeQuickConnectClient: @escaping (String) async throws -> (URL, any ConnectionClient) = { id in
             let client = try await QuickConnect.client(for: id)
             return (client.endpoint, client)
         },
         makeClient: @escaping (NASVendor, URL, Bool) -> any ConnectionClient = { vendor, url, allowHTTP in
        switch vendor {
        case .synology: SynologyClient(endpoint: url, allowInsecureHTTP: allowHTTP)
        case .fnos: FnOSClient(endpoint: url, allowInsecureHTTP: allowHTTP)
        }
    }) {
        self.makeClient = makeClient
        self.makeQuickConnectClient = makeQuickConnectClient
        self.credentialStore = credentialStore
        restoreSavedCredentials()
    }

    func connect() async {
        guard !busy, !connected || preparingReplacement else { return }
        busy = true
        message = nil
        let shouldRemember = rememberCredentialsForLogin
        var pendingClient: (any ConnectionClient)?
        var stage = "地址校验"
        defer { busy = false; password = ""; otp = "" }
        do {
            let selectedVendor = vendor
            let selectedMode = connectionMode
            let selectedUsername = username
            let selectedPassword = password
            let selectedOTP = otp
            let url: URL
            let permitsHTTP: Bool
            let candidate: any ConnectionClient
            var selectedFNID: String?
            var selectedQuickConnectID: String?
            switch selectedMode {
            case .direct:
                permitsHTTP = allowHTTP
                url = try validatedEndpoint(address, allowHTTP: permitsHTTP)
                candidate = makeClient(selectedVendor, url, permitsHTTP)
            case .fnConnect:
                stage = "FN ID 校验"
                guard selectedVendor == .fnos else { throw ConnectionError.invalidConnectionMode }
                permitsHTTP = false
                let input = fnID.trimmingCharacters(in: .whitespacesAndNewlines)
                url = try fnConnectEndpoint(input)
                selectedFNID = input.lowercased()
                candidate = makeClient(selectedVendor, url, permitsHTTP)
            case .quickConnect:
                stage = "QuickConnect ID 校验"
                guard selectedVendor == .synology else { throw ConnectionError.invalidConnectionMode }
                let id = try QuickConnect.normalizedID(quickConnectID)
                selectedQuickConnectID = id
                permitsHTTP = false
                stage = "查找 QuickConnect 路线"
                (url, candidate) = try await makeQuickConnectClient(id)
                guard vendor == selectedVendor, connectionMode == selectedMode,
                      (try? QuickConnect.normalizedID(quickConnectID)) == id,
                      username == selectedUsername, password == selectedPassword, otp == selectedOTP else {
                    throw ConnectionError.loginInputChanged
                }
            }
            let loginRecord = SavedCredentials(vendor: selectedVendor,
                                               address: selectedQuickConnectID == nil ? url.absoluteString : "",
                                               allowHTTP: permitsHTTP, username: selectedUsername, password: selectedPassword,
                                               fnID: selectedFNID, quickConnectID: selectedQuickConnectID)
            pendingClient = candidate
            stage = "登录"
            let savedConnection = try loginRecord.connection(requirePassword: false)
            try await candidate.login(username: selectedUsername, password: selectedPassword,
                                      otp: selectedOTP.isEmpty ? nil : selectedOTP)
            stage = "读取容器列表"
            let fetched = try await candidate.containers()
            try Task.checkCancellation()
            let previous = removeConnection()
            client = candidate
            activeConnectionIdentity = savedConnection.id
            containers = fetched
            containersUpdatedAt = Date()
            activeVendor = selectedVendor
            activeAddress = url.absoluteString
            connectionID = UUID()
            connected = true
            preparingReplacement = false
            loginRememberOverride = nil
            preparedSavedConnectionID = nil
            message = "已从 NAS 读取容器列表。"
            if shouldRemember {
                rememberCredentials = true
                do {
                    guard !selectedPassword.isEmpty else { throw CredentialStoreError.invalidRecord }
                    let remaining = try savedRecords().filter { $0.connection.id != savedConnection.id }
                    try credentialStore.save([loginRecord] + remaining.map(\.credentials))
                    savedConnections = [savedConnection] + remaining.map(\.connection)
                    message = "已读取容器列表，并将账号密码保存在本机钥匙串。"
                } catch {
                    message = "NAS 已连接，但本次账号密码未能保存：\(error.localizedDescription)；已有保存记录未更新。"
                }
            }
            if let previous, previous !== candidate { try? await previous.logout() }
        } catch {
            if let pendingClient, pendingClient !== client { try? await pendingClient.logout() }
            let detail = connected ? "当前连接继续使用，敏感输入已清除。" : "本次连接已关闭，敏感输入已清除。请处理上述问题后重新连接。"
            message = "连接未完成（\(stage)）：\(error.localizedDescription)\n\(detail)"
        }
    }

    func refresh() async {
        guard !busy, connected, let client else { return }
        busy = true
        defer { busy = false }
        do {
            containers = try await client.containers()
            containersUpdatedAt = Date()
            message = "已刷新 NAS 返回的容器状态。"
        } catch {
            await clearConnection()
            message = "连接已结束：\(error.localizedDescription)\n请重新登录以读取最新状态。"
        }
    }

    func perform(_ action: ContainerAction, container: ManagedContainer) async {
        guard !busy, let client, let target = configurationTarget(id: container.id) else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.perform(action, on: target)
            containers = try await client.containers()
            containersUpdatedAt = Date()
            message = "已提交\(action.displayName)，并重新读取状态；请检查容器是否达到预期状态。"
        } catch {
            await clearConnection()
            message = "操作未确认完成：\(error.localizedDescription)\n本次连接已关闭。请重新登录核对容器实际状态，不要直接重复操作。"
        }
    }

    func loadProjects() async {
        guard !busy, connected, let client else { return }
        busy = true
        defer { busy = false }
        do {
            projects = try await client.projectSummaries()
            message = "已读取项目列表。"
        } catch {
            await clearConnection()
            message = "读取项目列表失败：\(error.localizedDescription)\n请重新登录后重试。"
        }
    }

    func loadProjectContainers(_ project: ProjectSummary, connectionID: UUID) async -> [ManagedContainer]? {
        guard !busy, !Task.isCancelled, let client = projectClient(for: project, connectionID: connectionID) else { return nil }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let summaries = try await client.projectSummaries()
            try Task.checkCancellation()
            projects = summaries
            guard summaries.filter({ $0.matches(project) }).count == 1 else { throw ConnectionError.projectUnavailable }
            return try await readProjectContainers(project, from: client)
        } catch is CancellationError {
            return nil
        } catch {
            if !Task.isCancelled { message = "读取项目服务失败：\(error.localizedDescription)" }
            return nil
        }
    }

    func performProject(_ action: ComposeProjectAction, project: ProjectSummary,
                        connectionID: UUID) async -> [ManagedContainer]? {
        guard !busy, !Task.isCancelled, let client = projectClient(for: project, connectionID: connectionID) else { return nil }
        busy = true
        message = nil
        defer { busy = false }
        let verb = action == .start ? "启动" : "停止"
        do {
            try await client.performProject(action, on: project)
        } catch {
            message = "项目\(verb)未确认：\(error.localizedDescription)\n请刷新项目服务并核对实际状态后再操作。"
            return nil
        }
        do {
            projects = try await client.projectSummaries()
            let members = try await readProjectContainers(project, from: client)
            message = "NAS 已确认项目 \(project.name) 的容器已\(verb)。"
            return members
        } catch {
            message = "NAS 已确认项目\(verb)，但服务列表刷新失败。请重新读取项目服务。"
            return nil
        }
    }

    private func projectClient(for project: ProjectSummary, connectionID: UUID) -> (any ConnectionClient)? {
        guard connected, self.connectionID == connectionID, project.identity != nil,
              projects?.filter({ $0.matches(project) }).count == 1 else { return nil }
        return client
    }

    private func readProjectContainers(_ project: ProjectSummary, from client: any ConnectionClient) async throws -> [ManagedContainer] {
        let members = try await client.projectContainers(for: project)
        let updated = try await client.containers()
        try Task.checkCancellation()
        let memberIDs = Set(members.map(\.id))
        let verified = updated.filter { memberIDs.contains($0.id) }
        guard members.count == memberIDs.count, verified.count == members.count,
              Set(verified.map(\.id)) == memberIDs else { throw ConnectionError.projectUnavailable }
        containers = updated
        containersUpdatedAt = Date()
        return verified.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func deployCompose(_ deployment: ComposeDeployment, connectionID: UUID) async -> Bool {
        guard !busy, connected, self.connectionID == connectionID, let client else {
            message = "当前连接已变更或正在处理其他请求，请检查部署目标后重试。"
            return false
        }
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await client.deployCompose(name: deployment.name, directory: deployment.directory, yaml: deployment.yaml)
        } catch {
            projects = nil
            switch error {
            case FnOSError.notAuthenticated, FnOSError.composeStageFailed,
                 SynologyError.notAuthenticated, SynologyError.sessionRejected:
                await clearConnection()
            default: break
            }
            message = "部署未确认完成。\(error.localizedDescription)\n请核对 NAS 上的项目、容器和本次项目目录后再处理。"
            return false
        }
        do {
            projects = try await client.projectSummaries()
            containers = try await client.containers()
            containersUpdatedAt = Date()
            message = "项目 \(deployment.name) 已创建，NAS 已确认容器运行。"
        } catch {
            projects = nil
            message = "NAS 已确认项目容器运行。列表刷新失败，请重新连接后核对。"
        }
        return true
    }

    func loadImages() async {
        guard !busy, connected, let client else { return }
        busy = true
        defer { busy = false }
        do {
            images = try await fetchImages(from: client)
            message = "已读取 NAS 上的 \(images?.count ?? 0) 个本地镜像。"
        } catch {
            await clearConnection()
            message = "镜像列表读取失败：\(error.localizedDescription)\n连接已关闭，请重新登录。"
        }
    }

    func searchImages(keyword: String, page: Int, pageSize: Int) async -> ImageSearchPage? {
        guard !busy, connected, let client = client as? FnOSClient else { return nil }
        busy = true
        defer { busy = false }
        do {
            let result = try await client.searchImages(keyword: keyword, page: page, pageSize: pageSize)
            message = "已读取镜像市场第 \(page) 页。"
            return ImageSearchPage(total: result.total, repositories: result.repositories.map {
                ImageSearchRepository(slug: $0.slug, description: $0.shortDescription,
                                      stars: $0.starCount, pulls: $0.pullCount)
            })
        } catch {
            await clearConnection()
            message = "镜像市场查询失败：\(error.localizedDescription)\n连接已关闭，请重新登录。"
            return nil
        }
    }

    func imageTags(repository: String) async -> [String]? {
        guard !busy, connected, let client = client as? FnOSClient else { return nil }
        busy = true
        defer { busy = false }
        do {
            let tags = try await client.imageTags(repository: repository)
            message = "已读取 \(repository) 的镜像标签。"
            return tags
        } catch {
            await clearConnection()
            message = "镜像标签读取失败：\(error.localizedDescription)\n连接已关闭，请重新登录。"
            return nil
        }
    }

    func pullImage(repository: String, tag: String) async {
        guard !busy, connected, let client else { return }
        guard !isImagePullPending else {
            message = "已有镜像下载待核对，请先刷新其状态，不要重复提交。"
            return
        }
        busy = true
        defer { busy = false }
        let reference = repository + ":" + tag
        do {
            if let client = client as? SynologyClient {
                let task = try await client.startImagePull(repository: repository, tag: tag)
                imagePullTask = ImagePullTask(reference: reference, taskID: task.taskID, state: .queued,
                                              message: "NAS 已接受下载任务；镜像尚未确认安装。")
            } else if let client = client as? FnOSClient {
                fnosPullRequest = try await client.startImagePull(repository: repository, tag: tag)
                imagePullTask = ImagePullTask(reference: reference, taskID: nil, state: .queued,
                                              message: "NAS 已接受下载任务；镜像尚未确认安装。")
            } else { throw ConnectionError.imagesUnavailable }
            message = nil
            startImagePullPolling()
        } catch {
            switch error {
            case FnOSError.invalidImageRequest, FnOSError.imageAlreadyPresent, FnOSError.imagePullAlreadyExists,
                 SynologyError.invalidParameter, SynologyError.apiUnavailable, SynologyError.apiFailure,
                 ConnectionError.imagesUnavailable:
                message = error.localizedDescription
            default:
                await clearConnection()
                message = "下载提交未确认：\(error.localizedDescription)\n请重新登录核对 NAS 上的镜像与任务，不要直接重复提交。"
            }
        }
    }

    private func startImagePullPolling() {
        imagePullPolling?.cancel()
        imagePullPolling = Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(120)
            while self?.imagePullTask?.state.canPoll == true {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, clock.now < deadline, let self,
                      self.imagePullTask?.state.canPoll == true else { break }
                await self.refreshImagePullTask(automatic: true)
            }
            if !Task.isCancelled { self?.imagePullPolling = nil }
        }
    }

    func refreshImagePullTask(automatic: Bool = false) async {
        guard !busy, connected, let client, let task = imagePullTask, !task.state.isTerminal else { return }
        busy = true
        defer { busy = false }
        do {
            if let client = client as? SynologyClient, let id = task.taskID {
                let status = try await client.imagePullStatus(taskID: id)
                switch status {
                case .running:
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: id, state: .downloading,
                                                  message: "NAS 仍在下载。")
                case .failed:
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: id, state: .failed,
                                                  message: "NAS 报告下载失败。")
                case .finished:
                    images = try await fetchImages(from: client)
                    let installed = images?.contains { $0.repoTags.contains(task.reference) } == true
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: id,
                                                  state: installed ? .installed : .unknown,
                                                  message: installed ? "镜像已出现在 NAS 本地列表。" : "任务已结束，但本地列表尚未找到该标签；请在 NAS 核对。")
                }
            } else if let client = client as? FnOSClient, let request = fnosPullRequest {
                let status = try await client.imagePullStatus(for: request)
                switch status {
                case .pending:
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: nil, state: .queued,
                                                  message: "暂未查到下载任务或目标镜像。")
                case .downloading(let download):
                    let progress: String
                    if let current = download.currentBytes, let total = download.totalBytes, total > 0 {
                        progress = "已下载 \(ByteCountFormatter.string(fromByteCount: current, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))。"
                    } else { progress = "NAS 正在下载。" }
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: nil, state: .downloading,
                                                  message: progress)
                case .failed:
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: nil, state: .failed,
                                                  message: "NAS 报告下载失败。")
                case .unknown:
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: nil, state: .unknown,
                                                  message: "NAS 返回未知下载状态；请在 NAS 核对。")
                case .available:
                    images = try await fetchImages(from: client)
                    let installed = images?.contains { $0.repoTags.contains(task.reference) } == true
                    imagePullTask = ImagePullTask(reference: task.reference, taskID: nil,
                                                  state: installed ? .installed : .unknown,
                                                  message: installed ? "镜像已出现在 NAS 本地列表。" : "刚才的镜像读取结果已变化，请在 NAS 核对。")
                }
            }
        } catch {
            if automatic { imagePullPolling = nil }
            await clearConnection()
            message = "下载状态无法确认：\(error.localizedDescription)\nNAS 上的任务可能仍在运行；请重新登录核对，勿直接重试。"
        }
    }

    private func fetchImages(from client: any ConnectionClient) async throws -> [ManagedImage] {
        if let client = client as? SynologyClient {
            let records = try await client.images()
            var byID: [String: ManagedImage] = [:]
            for record in records {
                let tags = record.tags.map { record.repository + ":" + $0 }
                let previous = byID[record.id]
                byID[record.id] = ManagedImage(id: record.id,
                    repoTags: Array(Set((previous?.repoTags ?? []) + tags)).sorted(),
                    sizeBytes: previous?.sizeBytes ?? record.size,
                    createdAt: previous?.createdAt ?? record.created.map(String.init))
            }
            return byID.values.sorted { ($0.repoTags.first ?? $0.id) < ($1.repoTags.first ?? $1.id) }
        }
        if let client = client as? FnOSClient {
            return try await client.images().map {
                ManagedImage(id: $0.id, repoTags: $0.repoTags, sizeBytes: $0.sizeBytes,
                             createdAt: $0.created.map(String.init))
            }
        }
        throw ConnectionError.imagesUnavailable
    }

    func configurationTarget(id: String) -> ManagedContainer? {
        guard connected, let activeVendor, !id.isEmpty else { return nil }
        let matches = containers.filter { $0.id == id }
        guard matches.count == 1, let container = matches.first else { return nil }
        if activeVendor == .synology {
            guard !container.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !containers.contains(where: { $0.id != id && $0.name == container.name }) else { return nil }
        }
        return container
    }

    func loadConfiguration(containerID: String) async -> ManagedContainerConfiguration? {
        guard !busy, let client, let container = configurationTarget(id: containerID) else { return nil }
        busy = true
        message = nil
        defer { busy = false }
        do {
            return try await client.configuration(for: container)
        } catch {
            switch error as? SynologyError {
            case .apiUnavailable, .apiFailure:
                message = "无法读取容器配置：\(error.localizedDescription)"
            default:
                await clearConnection()
                message = "读取容器配置失败：\(error.localizedDescription)\n请重新登录后重试。"
            }
            return nil
        }
    }

    func loadLogs(containerID: String, offset: Int = 0) async -> ContainerLogResult? {
        guard (0..<Self.logHistoryLimit).contains(offset), !busy, !Task.isCancelled,
              let activeVendor, activeVendor == .synology || offset == 0,
              let client, let container = configurationTarget(id: containerID) else { return nil }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let limit = activeVendor == .synology ? min(Self.recentLogLimit, Self.logHistoryLimit - offset) : Self.logHistoryLimit
            let page = try await client.logs(for: container, offset: offset, limit: limit)
            try Task.checkCancellation()
            return page
        } catch is CancellationError {
            return nil
        } catch let error as URLError where error.code == .cancelled {
            return nil
        } catch {
            if activeVendor == .fnos {
                message = "读取容器日志失败：\(error.localizedDescription)"
                return nil
            }
            await clearConnection()
            message = "读取容器日志失败：\(error.localizedDescription)\n请重新登录后重试。"
            return nil
        }
    }

    func followLogs(containerID: String, connectionID: UUID) async throws -> AsyncThrowingStream<FnOSLiveLogEvent, Error> {
        try Task.checkCancellation()
        guard self.connectionID == connectionID, activeVendor == .fnos,
              let client, let container = configurationTarget(id: containerID) else {
            throw ConnectionError.liveLogsUnavailable
        }
        return try await client.liveLogs(containerID: container.id)
    }

    func disconnect() async {
        guard !busy else { return }
        busy = true
        preparingReplacement = false
        loginRememberOverride = nil
        preparedSavedConnectionID = nil
        defer {
            busy = false
            username = ""
            if rememberCredentials { restoreSavedCredentials() }
        }
        let oldClient = removeConnection()
        do {
            try await oldClient?.logout()
            message = hasSavedCredentials ? "已退出；已保存的登录仍保留在本机钥匙串。" : "已退出，内存凭据已清除。"
        } catch {
            message = "连接已结束，服务器退出未确认：\(error.localizedDescription)"
        }
    }

    func setRememberCredentials(_ enabled: Bool) {
        guard !busy else { return }
        if enabled {
            rememberCredentials = true
            loginRememberOverride = nil
        } else {
            do {
                try credentialStore.delete()
                savedConnections = []
                rememberCredentials = false
                loginRememberOverride = nil
                preparedSavedConnectionID = nil
                password = ""
                otp = ""
                message = "已关闭记住登录并删除钥匙串记录。"
            } catch {
                message = "无法关闭记住登录：钥匙串记录删除失败，设置未改变。\(error.localizedDescription)"
            }
        }
    }

    func setRememberCredentialsForLogin(_ enabled: Bool) {
        guard !busy else { return }
        loginRememberOverride = enabled
    }

    func prepareNewConnection() {
        guard !busy else { return }
        preparingReplacement = connected
        clearLoginInputs()
        connectionMode = .direct
        loginRememberOverride = false
    }

    @discardableResult
    func prepareSavedConnection(_ id: SavedConnection.ID) -> Bool {
        guard !busy else { return false }
        do {
            let records = try savedRecords()
            savedConnections = records.map(\.connection)
            guard let selected = records.first(where: { $0.connection.id == id }) else {
                message = "此历史连接已移除。"
                return false
            }
            preparingReplacement = connected
            fillLogin(using: selected.credentials, connection: selected.connection)
            return true
        } catch {
            reportCredentialLoadFailure(error)
            return false
        }
    }

    @discardableResult
    func switchToSavedConnection(_ id: SavedConnection.ID) async -> Bool {
        guard !busy else { return false }
        if activeSavedConnectionID == id { return true }
        let previous = connectionID
        guard prepareSavedConnection(id) else { return false }
        await connect()
        return connected && connectionID != previous
    }

    func removeSavedConnection(_ id: SavedConnection.ID) {
        guard !busy else { return }
        do {
            let remaining = try savedRecords().filter { $0.connection.id != id }
            if remaining.isEmpty { try credentialStore.delete() }
            else { try credentialStore.save(remaining.map(\.credentials)) }
            savedConnections = remaining.map(\.connection)
            if remaining.isEmpty { rememberCredentials = false }
            if preparedSavedConnectionID == id {
                clearLoginInputs()
                loginRememberOverride = false
            }
            message = "已移除所选历史连接。"
        } catch {
            message = "无法移除历史连接：\(error.localizedDescription)"
        }
    }

    func restoreSavedCredentials() {
        guard !busy, !connected else { return }
        do {
            let records = try savedRecords()
            savedConnections = records.map(\.connection)
            guard let latest = records.first else { return }
            fillLogin(using: latest.credentials, connection: latest.connection)
            rememberCredentials = true
        } catch {
            reportCredentialLoadFailure(error)
        }
    }

    private func savedRecords() throws -> [(credentials: SavedCredentials, connection: SavedConnection)] {
        var seen = Set<SavedConnection.ID>()
        return try credentialStore.load().compactMap { record in
            let connection = try record.connection()
            return seen.insert(connection.id).inserted ? (record, connection) : nil
        }
    }

    private func fillLogin(using credentials: SavedCredentials, connection: SavedConnection) {
        vendor = credentials.vendor
        connectionMode = connection.mode
        fnID = credentials.fnID ?? ""
        quickConnectID = credentials.quickConnectID ?? ""
        address = connection.mode == .direct ? credentials.address : ""
        allowHTTP = credentials.allowHTTP
        username = credentials.username
        password = credentials.password
        otp = ""
        preparedSavedConnectionID = connection.id
        loginRememberOverride = true
    }

    private func reportCredentialLoadFailure(_ error: Error) {
        password = ""
        otp = ""
        message = "无法恢复已保存的登录：\(error.localizedDescription)"
    }

    func forgetCredentials() {
        guard !busy else { return }
        clearLoginInputs()
        do {
            try credentialStore.delete()
            savedConnections = []
            rememberCredentials = false
            loginRememberOverride = nil
            message = "已忘记登录，钥匙串记录和登录输入已清除。"
        } catch {
            message = "登录输入已清除，但钥匙串记录删除失败：\(error.localizedDescription)。请重试忘记登录。"
        }
    }

    private func clearLoginInputs() {
        password = ""
        otp = ""
        username = ""
        address = ""
        fnID = ""
        quickConnectID = ""
        allowHTTP = false
        preparedSavedConnectionID = nil
    }

    private func clearConnection() async {
        let oldClient = removeConnection()
        try? await oldClient?.logout()
    }

    private func removeConnection() -> (any ConnectionClient)? {
        let previous = client
        client = nil
        imagePullPolling?.cancel()
        imagePullPolling = nil
        fnosPullRequest = nil
        connected = false
        activeVendor = nil
        activeAddress = nil
        activeConnectionIdentity = nil
        password = ""
        otp = ""
        containers = []
        images = nil
        imagePullTask = nil
        containersUpdatedAt = nil
        projects = nil
        return previous
    }
}

func fnConnectEndpoint(_ input: String) throws -> URL {
    let id = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...63).contains(id.utf8.count), id.first != "-", id.last != "-",
          id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
          let url = URL(string: "https://\(id.lowercased()).fnos.net") else {
        throw ConnectionError.invalidFNID
    }
    return url
}

func validatedEndpoint(_ text: String, allowHTTP: Bool) throws -> URL {
    guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(),
          scheme == "https" || (scheme == "http" && allowHTTP),
          let host = components.host, !host.isEmpty else { throw ConnectionError.invalidEndpoint }
    if ["quickconnect.to", "quickconnect.cn", "fnos.net"].contains(
        host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    ) { throw ConnectionError.vendorPortalAddress }
    guard components.user == nil, components.password == nil,
          components.query == nil, components.fragment == nil,
          components.path.isEmpty || components.path == "/",
          components.port.map({ (1...65535).contains($0) }) ?? true,
          let url = components.url else { throw ConnectionError.invalidEndpoint }
    return url
}

enum ConnectionError: LocalizedError {
    case invalidEndpoint, invalidFNID, invalidConnectionMode, loginInputChanged, vendorPortalAddress
    case disconnected, imagesUnavailable, liveLogsUnavailable, composeUnavailable, projectUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "请输入完整 HTTPS 地址（可含端口），不要包含账号、密码或页面路径。HTTP 必须显式开启。"
        case .invalidFNID: "请输入飞牛 NAS 设置中的 FN ID。只可使用英文字母、数字和短横线。"
        case .invalidConnectionMode: "请选择当前 NAS 支持的 App 内连接方式。"
        case .loginInputChanged: "连接信息已变更，请确认后重新连接。"
        case .vendorPortalAddress: "这是厂商远程访问网页。请切换到 QuickConnect 或 FN Connect 并填写设备 ID。"
        case .disconnected: "请先连接 NAS。"
        case .imagesUnavailable: "镜像功能尚未接入当前连接。"
        case .liveLogsUnavailable: "当前连接或容器已变更，请返回容器列表重试。"
        case .composeUnavailable: "当前连接不支持 Compose 部署。"
        case .projectUnavailable: "无法确认当前项目或服务的身份，请刷新项目列表。"
        }
    }
}

struct SavedConnection: Identifiable, Equatable {
    struct ID: Hashable {
        let vendor: NASVendor
        let mode: NASConnectionMode
        let destination: String
        let username: String
    }

    let id: ID
    var vendor: NASVendor { id.vendor }
    var mode: NASConnectionMode { id.mode }
    var destination: String { id.destination }
    var username: String { id.username }
}

struct SavedCredentials: Codable, Equatable {
    let vendor: NASVendor
    let address: String
    let allowHTTP: Bool
    let username: String
    let password: String
    var fnID: String? = nil
    var quickConnectID: String? = nil

    func connection(requirePassword: Bool = true) throws -> SavedConnection {
        guard !username.isEmpty, !requirePassword || !password.isEmpty else { throw CredentialStoreError.invalidRecord }
        let mode: NASConnectionMode
        let destination: String
        if let quickConnectID {
            guard vendor == .synology, fnID == nil, !allowHTTP, address.isEmpty,
                  try QuickConnect.normalizedID(quickConnectID) == quickConnectID else {
                throw CredentialStoreError.invalidRecord
            }
            mode = .quickConnect
            destination = quickConnectID
        } else if let fnID {
            guard vendor == .fnos, !allowHTTP, try fnConnectEndpoint(fnID).absoluteString == address else {
                throw CredentialStoreError.invalidRecord
            }
            mode = .fnConnect
            destination = fnID.lowercased()
        } else {
            let url = try validatedEndpoint(address, allowHTTP: allowHTTP)
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw CredentialStoreError.invalidRecord
            }
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            components.path = ""
            if (components.scheme == "https" && components.port == 443)
                || (components.scheme == "http" && components.port == 80) {
                components.port = nil
            }
            guard let canonical = components.string else { throw CredentialStoreError.invalidRecord }
            mode = .direct
            destination = canonical
        }
        return SavedConnection(id: .init(vendor: vendor, mode: mode, destination: destination, username: username))
    }
}

@MainActor
protocol CredentialStore {
    func load() throws -> [SavedCredentials]
    func save(_ credentials: [SavedCredentials]) throws
    func delete() throws
}

struct KeychainCredentialStore: CredentialStore {
    let service: String
    init(service: String = "net.qcdocker.validation.credentials") { self.service = service }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "last-successful-login",
         kSecAttrSynchronizable as String: false]
    }
    func load() throws -> [SavedCredentials] {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialStoreError.status(status) }
        guard let data = result as? Data else { throw CredentialStoreError.invalidRecord }
        let decoder = JSONDecoder()
        if let records = try? decoder.decode([SavedCredentials].self, from: data) { return records }
        if let legacy = try? decoder.decode(SavedCredentials.self, from: data) { return [legacy] }
        throw CredentialStoreError.invalidRecord
    }
    func save(_ credentials: [SavedCredentials]) throws {
        let data = try JSONEncoder().encode(credentials)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item.merge(attributes) { _, value in value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw CredentialStoreError.status(added) }
        } else if status != errSecSuccess { throw CredentialStoreError.status(status) }
    }
    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialStoreError.status(status) }
    }
}

enum CredentialStoreError: LocalizedError {
    case status(OSStatus), invalidRecord
    var errorDescription: String? {
        switch self {
        case .status(let code): "钥匙串操作失败（状态码：\(code)）。"
        case .invalidRecord: "已保存的登录数据无法识别。"
        }
    }
}
