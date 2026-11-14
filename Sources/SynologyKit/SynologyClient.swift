import Foundation
import QCCore

// Independent implementation; no DSContainerManager source copied.
// Auth/discovery: Synology DSM Login Web API Guide (2023-04-19).
// Container API parameters cross-checked against MIT N4S4/synology-api/docker_api.py.
// JSON parameter types and mixed image/Image list fields: MIT ryantenney/synodock/internal/dsm/client.go.
// Synthetic tests do not establish real DSM/package compatibility.

public enum SynologyError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint, insecureTransport, malformedResponse, notAuthenticated, operationInProgress
    case otpRequired, invalidOTP, authenticationFailed
    case sessionRejected(code: Int, api: String, method: String)
    case apiUnavailable(String), apiFailure(Int), httpStatus(Int)
    case invalidParameter(String)
    case imagePullSubmissionUncertain
    case composeConflict, composeDirectoryUncertain, composeCreationUncertain, composeStartUncertain
    case composeBuildFailed(Int), composeNotRunning
    case composeCreateRejected(Int), composeStartRejected(Int)
    case composeProjectChanged, composeMembersUnavailable, composeActionFailed(Int), composeActionUnconfirmed

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "请输入有效的 NAS 地址，不要包含账号、查询参数或片段。"
        case .insecureTransport: "默认要求 HTTPS；仅在可信网络中显式启用 HTTP。"
        case .malformedResponse: "NAS 返回了无法识别的响应。"
        case .notAuthenticated: "请先登录 NAS。"
        case .operationInProgress: "正在处理群晖请求，请等待完成。"
        case .otpRequired: "请输入群晖两步验证码。"
        case .invalidOTP: "群晖两步验证码无效。"
        case .authenticationFailed: "群晖登录失败，请检查账号和权限。"
        case let .sessionRejected(code, api, method):
            "\(Self.sessionReason(code))（DSM \(code)，\(api).\(method)）。"
        case let .apiUnavailable(api): "NAS 未提供兼容接口：\(api)"
        case let .apiFailure(code): "群晖拒绝了请求，错误代码：\(code)。"
        case let .httpStatus(code): "NAS 返回 HTTP \(code)。"
        case let .invalidParameter(parameter): "群晖请求参数无效：\(parameter)。"
        case .imagePullSubmissionUncertain:
            "未能确认镜像拉取任务是否已提交。NAS 可能仍在下载；请先在 Container Manager 核对任务或镜像列表，不要直接重复拉取。"
        case .composeConflict: "群晖上已有同名项目或目录。请换一个项目名。"
        case .composeDirectoryUncertain: "未能确认项目目录是否已创建。请先在 File Station 核对。"
        case .composeCreationUncertain: "项目目录已创建，项目是否创建尚未确认。请在群晖 Container Manager 核对。"
        case .composeStartUncertain: "项目已创建，启动结果尚未确认。请先核对群晖项目和容器的状态。"
        case let .composeBuildFailed(code): "群晖项目已创建，启动失败（退出码 \(code)）。请在 Container Manager 查看部署日志。"
        case .composeNotRunning: "群晖项目已创建，但尚未确认其容器全部运行。请查看项目状态。"
        case let .composeCreateRejected(code): "项目目录已创建，群晖拒绝创建项目（错误码 \(code)）。"
        case let .composeStartRejected(code): "项目已创建，群晖拒绝启动（错误码 \(code)）。请在 Container Manager 查看项目状态。"
        case .composeProjectChanged: "群晖上的项目已变更，请刷新项目列表。"
        case .composeMembersUnavailable: "无法核对项目的容器成员，请先刷新项目服务。"
        case let .composeActionFailed(code): "项目操作失败（退出码 \(code)）。请在 Container Manager 查看项目日志。"
        case .composeActionUnconfirmed: "群晖尚未确认项目及其所有容器达到目标状态。"
        }
    }

    private static func sessionReason(_ code: Int) -> String {
        switch code {
        case 106: "群晖会话已超时，请重新登录"
        case 107: "群晖检测到重复登录，请重新登录"
        case 150: "请求来源 IP 与登录时不一致，请检查代理或连接入口"
        default: "群晖拒绝了会话认证，请检查会话令牌或安全验证兼容性"
        }
    }
}

// All redirects are rejected so credentials never migrate to a different origin.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor SynologyClient {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    static let maximumComposeResponseBytes = 2 * 1_024 * 1_024
    public nonisolated let endpoint: URL
    private let allowInsecureHTTP: Bool
    private let transport: Transport
    private let composeTransport: Transport
    private var sessionID: String?
    private var synoToken: String?
    private var apiInfo: [String: APIInfo] = [:]
    private var operationInProgress = false
    private let authAPI = "SYNO.API.Auth"
    private let containerAPI = "SYNO.Docker.Container"
    private let logAPI = "SYNO.Docker.Container.Log"
    private let projectAPI = "SYNO.Docker.Project"
    private let imageAPI = "SYNO.Docker.Image"
    private let fileListAPI = "SYNO.FileStation.List"
    private let folderCreateAPI = "SYNO.FileStation.CreateFolder"

    public init(endpoint: URL, allowInsecureHTTP: Bool = false) {
        self.endpoint = endpoint
        self.allowInsecureHTTP = allowInsecureHTTP
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        transport = { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw SynologyError.malformedResponse }
            return (data, response)
        }
        let composeConfiguration = URLSessionConfiguration.ephemeral
        composeConfiguration.httpCookieStorage = nil
        composeConfiguration.urlCache = nil
        composeConfiguration.timeoutIntervalForResource = 180
        let composeSession = URLSession(configuration: composeConfiguration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        composeTransport = { request in
            let (bytes, response) = try await composeSession.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw SynologyError.malformedResponse }
            guard (200..<300).contains(response.statusCode) else { throw SynologyError.httpStatus(response.statusCode) }
            var body = Data()
            for try await byte in bytes {
                guard body.count < Self.maximumComposeResponseBytes else { throw SynologyError.malformedResponse }
                body.append(byte)
            }
            return (body, response)
        }
    }

    init(endpoint: URL, allowInsecureHTTP: Bool = false, composeTransport: Transport? = nil,
         transport: @escaping Transport) {
        self.endpoint = endpoint
        self.allowInsecureHTTP = allowInsecureHTTP
        self.transport = transport
        self.composeTransport = composeTransport ?? transport
    }

    public func login(username: String, password: String, otp: String? = nil) async throws {
        try beginOperation()
        defer { operationInProgress = false }
        try await endSession()
        sessionID = nil
        synoToken = nil
        apiInfo = [:]
        try validateEndpoint()
        guard !username.isEmpty, !password.isEmpty else { throw SynologyError.authenticationFailed }
        try await discover(authenticated: false)
        var parameters = ["account": username, "passwd": password, "session": "QCDocker",
                          "format": "sid", "enable_syno_token": "yes"]
        if let otp, !otp.isEmpty { parameters["otp_code"] = otp }
        let data = try await call(api: authAPI, version: 6, method: "login", parameters: parameters, authenticated: false)
        let login = try decode(LoginData.self, data)
        guard !login.sid.isEmpty else { throw SynologyError.malformedResponse }
        sessionID = login.sid
        synoToken = login.synotoken
        do {
            try await discover(authenticated: true)
        } catch {
            try? await endSession()
            throw error
        }
    }

    public func containers() async throws -> [ManagedContainer] {
        try beginOperation()
        defer { operationInProgress = false }
        return try await readContainers().map(\.managed)
    }

    private func readContainers() async throws -> [ContainerRecord] {
        let data = try await call(api: containerAPI, version: 1, method: "list",
                                  parameters: ["type": "all", "offset": "0", "limit": "-1"])
        return try decode(ContainerList.self, data).containers
    }

    public func perform(_ action: ContainerAction, on container: ManagedContainer) async throws {
        try beginOperation()
        defer { operationInProgress = false }
        guard !container.name.isEmpty else { throw SynologyError.malformedResponse }
        _ = try await call(api: containerAPI, version: 1, method: action.rawValue,
                           parameters: ["name": container.name])
    }

    public func configuration(containerName: String) async throws -> ManagedContainerConfiguration {
        try beginOperation()
        defer { operationInProgress = false }
        guard !containerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SynologyError.invalidParameter("containerName")
        }
        let data = try await call(api: containerAPI, version: 1, method: "get", parameters: ["name": containerName])
        let detail = try decode(SynologyContainerDetail.self, data)
        if let name = detail.name, name != containerName, name != "/\(containerName)" {
            throw SynologyError.malformedResponse
        }
        return detail.configuration
    }

    public func logs(containerName: String, offset: Int = 0, limit: Int = 100) async throws -> ContainerLogPage {
        try beginOperation()
        defer { operationInProgress = false }
        guard !containerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SynologyError.invalidParameter("containerName")
        }
        guard offset >= 0 else { throw SynologyError.invalidParameter("offset") }
        guard (1...500).contains(limit) else { throw SynologyError.invalidParameter("limit") }
        let data = try await call(api: logAPI, version: 1, method: "get", parameters: [
            "name": containerName, "offset": String(offset), "limit": String(limit),
            "sort_dir": "DESC", "keyword": ""
        ])
        let page = try decode(ContainerLogPage.self, data)
        guard page.total >= 0 else { throw SynologyError.malformedResponse }
        return page
    }

    public func projects() async throws -> [SynologyProject] {
        try beginOperation()
        defer { operationInProgress = false }
        return try await readProjects()
    }

    public func projectContainers(id: String, name: String) async throws -> [ManagedContainer] {
        try beginOperation()
        defer { operationInProgress = false }
        let project = try await readProject(id: id, name: name)
        let ids = try memberIDs(in: project)
        guard let members = try await readProjectContainers(ids: ids) else { throw SynologyError.composeMembersUnavailable }
        return members.map(\.managed)
    }

    public func performProject(_ action: ComposeProjectAction, id: String, name: String) async throws {
        try beginOperation()
        defer { operationInProgress = false }
        let project = try await readProject(id: id, name: name)
        let ids = try memberIDs(in: project)
        guard !ids.isEmpty, let members = try await readProjectContainers(ids: ids) else {
            throw SynologyError.composeMembersUnavailable
        }
        let stoppedStates = ["stopped", "exited", "created"]
        func reachedTarget(_ project: SynologyProject, _ members: [ContainerRecord]) -> Bool {
            switch action {
            case .start:
                project.status.uppercased() == "RUNNING" && members.allSatisfy { $0.status.lowercased() == "running" }
            case .stop:
                project.status.uppercased() == "STOPPED" && members.allSatisfy { stoppedStates.contains($0.status.lowercased()) }
            }
        }
        if reachedTarget(project, members) { return }

        try Task.checkCancellation()
        do {
            try await composeAction(action.rawValue + "_stream", id: id)
        } catch SynologyError.composeBuildFailed(let code) {
            throw SynologyError.composeActionFailed(code)
        } catch let error as SynologyError {
            switch error {
            case .apiFailure, .apiUnavailable, .sessionRejected, .notAuthenticated: throw error
            default: break
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The stream can disconnect after DSM accepted the action. Reconcile by reading only.
        }
        for attempt in 0..<5 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            try Task.checkCancellation()
            let current = try await readProject(id: id, name: name)
            guard let currentIDs = current.containerIds else { continue }
            guard Set(currentIDs) == ids, currentIDs.count == ids.count else {
                throw SynologyError.composeProjectChanged
            }
            if let members = try await readProjectContainers(ids: ids), reachedTarget(current, members) { return }
        }
        throw SynologyError.composeActionUnconfirmed
    }

    private func readProject(id: String, name: String) async throws -> SynologyProject {
        guard UUID(uuidString: id) != nil, !name.isEmpty else { throw SynologyError.invalidParameter("project") }
        guard let project = try await readProjects().first(where: { $0.id == id && $0.name == name }) else {
            throw SynologyError.composeProjectChanged
        }
        return project
    }

    private func memberIDs(in project: SynologyProject) throws -> Set<String> {
        guard let ids = project.containerIds, !ids.contains(""), Set(ids).count == ids.count else {
            throw SynologyError.composeMembersUnavailable
        }
        return Set(ids)
    }

    private func readProjects() async throws -> [SynologyProject] {
        let data = try await call(api: projectAPI, version: 1, method: "list", parameters: [:])
        let projects = try decode([String: SynologyProject].self, data)
        for (key, project) in projects {
            guard UUID(uuidString: key) != nil, project.id == key else {
                throw SynologyError.malformedResponse
            }
        }
        return projects.values.sorted {
            $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name
        }
    }

    /// Creates a new project in its own child of the selected shared directory and confirms its containers are running.
    public func deployCompose(name: String, directory: String, yaml: String) async throws {
        let deployment = try ComposeDeployment(name: name, directory: directory, yaml: yaml)
        try beginOperation()
        defer { operationInProgress = false }
        try await discoverComposeFiles()
        try requireAPI(projectAPI, version: 1)
        try requireAPI(containerAPI, version: 1)
        let existingProjects = try await readProjects()
        guard !existingProjects.contains(where: { $0.name == deployment.name }) else {
            throw SynologyError.composeConflict
        }
        _ = try await readComposeFolder(deployment.directory, limit: 1)
        do {
            _ = try await readComposeFolder(deployment.projectDirectory, limit: 1)
            throw SynologyError.composeConflict
        } catch SynologyError.apiFailure(408) {
            // An existing folder cannot be reused for a new project.
        }

        do {
            let data = try await call(api: folderCreateAPI, version: 2, method: "create",
                parameters: ["force_parent": "false"],
                arrays: ["folder_path": [deployment.directory], "name": [deployment.name]])
            let created = try decode(ComposeFolders.self, data)
            guard created.folders.count == 1, let folder = created.folders.first, folder.isDirectory,
                  folder.path == deployment.projectDirectory else { throw SynologyError.malformedResponse }
        } catch {
            try throwComposeMutationError(error, uncertain: .composeDirectoryUncertain)
        }
        guard try await readComposeFolder(deployment.projectDirectory, limit: 1).total == 0 else {
            throw SynologyError.composeConflict
        }

        let identity: ComposeProjectIdentity
        do {
            let data = try await call(api: projectAPI, version: 1, method: "create", parameters: [
                "name": deployment.name, "share_path": deployment.projectDirectory,
                "content": deployment.yaml, "enable_service_portal": "false"
            ])
            identity = try decode(ComposeProjectIdentity.self, data)
            guard identity.name == deployment.name, UUID(uuidString: identity.id) != nil,
                  !existingProjects.contains(where: { $0.id.caseInsensitiveCompare(identity.id) == .orderedSame }) else {
                throw SynologyError.malformedResponse
            }
        } catch SynologyError.apiFailure(let code) {
            throw SynologyError.composeCreateRejected(code)
        } catch {
            try throwComposeMutationError(error, uncertain: .composeCreationUncertain)
        }

        do {
            try await composeAction("build_stream", id: identity.id)
        } catch SynologyError.apiFailure(let code) {
            throw SynologyError.composeStartRejected(code)
        } catch let error as SynologyError {
            if case .composeBuildFailed = error { throw error }
            throw SynologyError.composeStartUncertain
        } catch {
            throw SynologyError.composeStartUncertain
        }
        do {
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                let projects = try await readProjects()
                guard let project = projects.first(where: { $0.id == identity.id && $0.name == identity.name }) else { continue }
                if project.status.uppercased() == "RUNNING", let ids = project.containerIds, !ids.isEmpty,
                   try await composeContainersRunning(ids: ids) { return }
            }
        } catch {
            throw SynologyError.composeStartUncertain
        }
        throw SynologyError.composeNotRunning
    }

    private func discoverComposeFiles() async throws {
        guard sessionID != nil else { throw SynologyError.notAuthenticated }
        let apis = [fileListAPI, folderCreateAPI]
        guard apis.contains(where: { apiInfo[$0] == nil }) else { return }
        var params = ["api": "SYNO.API.Info", "version": "1", "method": "query",
                      "query": apis.joined(separator: ",")]
        addSession(to: &params)
        let response = try await request(path: "entry.cgi", parameters: params, login: false)
        apiInfo.merge(try decode([String: APIInfo].self, response)) { _, new in new }
    }

    private func readComposeFolder(_ path: String, limit: Int) async throws -> ComposeFileListing {
        let data = try await call(api: fileListAPI, version: 2, method: "list",
                                  parameters: ["folder_path": path, "limit": String(limit)])
        let listing = try decode(ComposeFileListing.self, data)
        guard listing.total >= listing.files.count, listing.offset == 0 else { throw SynologyError.malformedResponse }
        return listing
    }

    private func composeAction(_ method: String, id: String) async throws {
        let data = try await call(api: projectAPI, version: 1, method: method, parameters: ["id": id], stream: true)
        do {
            let code = try Self.composeExitCode(data)
            guard code == 0 else { throw SynologyError.composeBuildFailed(code) }
        } catch SynologyError.apiFailure(let code) {
            throw responseError(code, api: projectAPI, method: method, login: false)
        }
    }

    static func composeExitCode(_ data: Data) throws -> Int {
        guard data.count <= maximumComposeResponseBytes, let text = String(data: data, encoding: .utf8) else {
            throw SynologyError.malformedResponse
        }
        var exitCode: Int?
        for line in text.components(separatedBy: .newlines) {
            let payload = (line.hasPrefix("data:") ? String(line.dropFirst(5)) : line)
                .trimmingCharacters(in: .whitespaces)
            let bytes = Data(payload.utf8)
            if let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes), !envelope.success {
                guard let code = envelope.error?.code else { throw SynologyError.malformedResponse }
                throw SynologyError.apiFailure(code)
            }
            let message = (try? JSONDecoder().decode(String.self, from: bytes)) ?? payload
            for row in message.components(separatedBy: .newlines) {
                let marker = row.trimmingCharacters(in: .whitespaces)
                guard marker.hasPrefix("Exit Code:") else { continue }
                guard let code = Int(marker.dropFirst("Exit Code:".count).trimmingCharacters(in: .whitespaces)),
                      exitCode == nil || exitCode == code else { throw SynologyError.malformedResponse }
                exitCode = code
            }
        }
        guard let exitCode else { throw SynologyError.malformedResponse }
        return exitCode
    }

    private func composeContainersRunning(ids: [String]) async throws -> Bool {
        let memberIDs = Set(ids)
        guard !memberIDs.contains(""), memberIDs.count == ids.count else { return false }
        return try await readProjectContainers(ids: memberIDs)?.allSatisfy { $0.status.lowercased() == "running" } == true
    }

    private func readProjectContainers(ids: Set<String>) async throws -> [ContainerRecord]? {
        guard !ids.isEmpty else { return [] }
        let members = try await readContainers().filter { $0.id.map(ids.contains) == true }
        guard members.count == ids.count, Set(members.compactMap(\.id)) == ids else { return nil }
        return members
    }

    private func throwComposeMutationError(_ error: any Error, uncertain: SynologyError) throws -> Never {
        if let error = error as? SynologyError {
            switch error {
            case .apiFailure, .apiUnavailable, .sessionRejected, .notAuthenticated: throw error
            default: break
            }
        }
        throw uncertain
    }


    public func images() async throws -> [SynologyImage] {
        try beginOperation()
        defer { operationInProgress = false }
        let data = try await call(api: imageAPI, version: 1, method: "list",
                                  parameters: ["limit": "-1", "offset": "0", "show_dsm": "false"])
        let images = try decode(ImageListResponse.self, data).images
        guard images.allSatisfy({ !$0.id.isEmpty && ($0.size.map { $0 >= 0 } ?? true) }) else {
            throw SynologyError.malformedResponse
        }
        return images.sorted {
            if $0.repository != $1.repository { return $0.repository < $1.repository }
            if $0.id != $1.id { return $0.id < $1.id }
            return $0.tags.lexicographicallyPrecedes($1.tags)
        }
    }

    /// Submits one pull to the NAS's default registry. A returned task is not completion.
    /// The caller retains the task ID and polls it explicitly; this method never retries.
    public func startImagePull(repository: String, tag: String = "latest") async throws -> SynologyImagePullTask {
        try beginOperation()
        defer { operationInProgress = false }
        try validateImageReference(repository: repository, tag: tag)
        // Do not wrap local preconditions as an uncertain network submission.
        guard sessionID != nil else { throw SynologyError.notAuthenticated }
        guard let info = apiInfo[imageAPI], info.minVersion <= 1, info.maxVersion >= 1 else {
            throw SynologyError.apiUnavailable(imageAPI)
        }
        do {
            let data = try await call(api: imageAPI, version: 1, method: "pull_start", parameters: [
                "repository": repository, "tag": tag, "registry": "", "username": "", "password": ""
            ])
            let task = try decode(SynologyImagePullTask.self, data)
            guard !task.taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SynologyError.malformedResponse
            }
            return task
        } catch let error as SynologyError {
            switch error {
            case .apiFailure, .sessionRejected, .notAuthenticated, .apiUnavailable:
                throw error
            default:
                throw SynologyError.imagePullSubmissionUncertain
            }
        } catch {
            throw SynologyError.imagePullSubmissionUncertain
        }
    }

    /// Reads one task snapshot. A polling error does not mean the server cancelled the pull.
    public func imagePullStatus(taskID: String) async throws -> SynologyImagePullStatus {
        try beginOperation()
        defer { operationInProgress = false }
        guard !taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SynologyError.invalidParameter("taskID")
        }
        let data = try await call(api: imageAPI, version: 1, method: "pull_status", parameters: ["task_id": taskID])
        return try decode(ImagePullStatusResponse.self, data).status
    }

    private func validateImageReference(repository: String, tag: String) throws {
        // This first implementation accepts public repository/tag references, not URLs,
        // digests, embedded tags, registry credentials or custom registry hostnames.
        let component = #"[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*"#
        let pattern = "\\A\(component)(?:/\(component))?\\z"
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard repository.utf8.count <= 255,
              repository.range(of: pattern, options: .regularExpression) != nil,
              !(parts.count == 2 && (parts[0].contains(".") || parts[0] == "localhost")) else {
            throw SynologyError.invalidParameter("repository")
        }
        guard tag.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z"#, options: .regularExpression) != nil else {
            throw SynologyError.invalidParameter("tag")
        }
    }

    public func logout() async throws {
        try beginOperation()
        defer { operationInProgress = false }
        try await endSession()
    }

    // Actor methods can interleave at awaits; a previous response must not clear a newer session.
    private func beginOperation() throws {
        guard !operationInProgress else { throw SynologyError.operationInProgress }
        operationInProgress = true
    }

    private func endSession() async throws {
        defer { sessionID = nil; synoToken = nil }
        guard sessionID != nil else { return }
        _ = try await call(api: authAPI, version: 6, method: "logout", parameters: ["session": "QCDocker"])
    }

    private func validateEndpoint() throws {
        guard let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { throw SynologyError.invalidEndpoint }
        if scheme == "http", !allowInsecureHTTP { throw SynologyError.insecureTransport }
    }

    private func discover(authenticated: Bool) async throws {
        var params = ["api": "SYNO.API.Info", "version": "1", "method": "query",
                      "query": authenticated ? [authAPI, containerAPI, logAPI, projectAPI, imageAPI].joined(separator: ",") : authAPI]
        if authenticated { addSession(to: &params) }
        let response = try await request(path: "entry.cgi", parameters: params, login: false)
        apiInfo.merge(try decode([String: APIInfo].self, response)) { _, new in new }
    }

    private func call(api: String, version: Int, method: String,
                      parameters: [String: String], authenticated: Bool = true,
                      arrays: [String: [String]] = [:], stream: Bool = false) async throws -> Data {
        if authenticated, sessionID == nil { throw SynologyError.notAuthenticated }
        let info = try requireAPI(api, version: version)
        var params = parameters
        if info.requestFormat == "JSON" {
            for (key, value) in parameters {
                let encoded: Data
                if ["offset", "limit"].contains(key), let number = Int(value) {
                    encoded = try JSONEncoder().encode(number)
                } else if ["show_dsm", "enable_service_portal", "force_parent", "preserve_content", "recursive"].contains(key),
                          let boolean = Bool(value) {
                    encoded = try JSONEncoder().encode(boolean)
                } else {
                    encoded = try JSONEncoder().encode(value)
                }
                params[key] = String(decoding: encoded, as: UTF8.self)
            }
        }
        for (key, value) in arrays {
            params[key] = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        params["api"] = api
        params["version"] = String(version)
        params["method"] = method
        if authenticated { addSession(to: &params) }
        return try await request(path: info.path, parameters: params, login: api == authAPI && method == "login", stream: stream)
    }

    @discardableResult
    private func requireAPI(_ api: String, version: Int) throws -> APIInfo {
        guard let info = apiInfo[api], info.minVersion <= version, info.maxVersion >= version else {
            throw SynologyError.apiUnavailable(api)
        }
        return info
    }

    private func addSession(to parameters: inout [String: String]) {
        parameters["_sid"] = sessionID
    }

    private func request(path: String, parameters: [String: String], login: Bool, stream: Bool = false) async throws -> Data {
        // API discovery must not turn a server-controlled path into a credential destination.
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), !path.contains("?"),
              !path.contains("#"), !path.contains("%"), !path.contains("\\"),
              !path.split(separator: "/").contains("..") else { throw SynologyError.malformedResponse }
        let url = endpoint.appendingPathComponent("webapi").appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = stream ? 90 : 30
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "*/*" : "application/json", forHTTPHeaderField: "Accept")
        // DSM's CSRF check reads this header, not a SynoToken field in the POST body.
        if parameters["_sid"] != nil, let synoToken {
            request.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN")
        }
        request.httpBody = Self.formEncode(parameters)
        let (data, response) = try await (stream ? composeTransport : transport)(request)
        guard (200..<300).contains(response.statusCode) else { throw SynologyError.httpStatus(response.statusCode) }
        if stream { return data }
        let envelope = try decode(Envelope.self, data)
        if !envelope.success {
            guard let code = envelope.error?.code else { throw SynologyError.malformedResponse }
            throw responseError(code, api: parameters["api"] ?? "unknown", method: parameters["method"] ?? "unknown", login: login)
        }
        // Serialize only the payload; actions may legitimately omit it.
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SynologyError.malformedResponse
        }
        guard let payload = object["data"] else { return Data("null".utf8) }
        return try JSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])
    }

    private func responseError(_ code: Int, api: String, method: String, login: Bool) -> SynologyError {
        if [106, 107, 119, 150].contains(code) {
            sessionID = nil
            synoToken = nil
            return .sessionRejected(code: code, api: api, method: method)
        }
        if login {
            switch code {
            case 403, 406: return .otpRequired
            case 404: return .invalidOTP
            case 400, 401, 402: return .authenticationFailed
            default: break
            }
        }
        return .apiFailure(code)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw SynologyError.malformedResponse }
    }

    static func formEncode(_ parameters: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return Data(parameters.sorted { $0.key < $1.key }.map {
            "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&").utf8)
    }
}

private struct APIInfo: Decodable, Sendable {
    let path: String
    let minVersion: Int
    let maxVersion: Int
    let requestFormat: String?
}
private struct LoginData: Decodable { let sid: String; let synotoken: String? }
private struct Envelope: Decodable { let success: Bool; let error: Failure? }
private struct Failure: Decodable { let code: Int }
private struct ComposeProjectIdentity: Decodable { let id: String; let name: String }
private struct ComposeFolders: Decodable { let folders: [ComposeFile] }
private struct ComposeFileListing: Decodable { let total: Int; let offset: Int; let files: [ComposeFile] }
private struct ComposeFile: Decodable {
    let path: String
    let isDirectory: Bool
    enum CodingKeys: String, CodingKey { case path, isDirectory = "isdir" }
}
private struct ContainerList: Decodable { let containers: [ContainerRecord] }
private struct ContainerRecord: Decodable {
    let id: String?
    let name: String
    let image: String
    let status: String
    let runtime: Runtime?

    var managed: ManagedContainer {
        ManagedContainer(id: id ?? name, name: name, image: image, state: status, startedAt: runtime?.StartedAt)
    }

    struct Runtime: Decodable { let StartedAt: String? }
    private enum CodingKeys: String, CodingKey { case id, name, image, imageUpper = "Image", status, runtime = "State" }
    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        status = try fields.decode(String.self, forKey: .status)
        runtime = try fields.decodeIfPresent(Runtime.self, forKey: .runtime)
        image = try fields.decodeIfPresent(String.self, forKey: .image)
            ?? fields.decode(String.self, forKey: .imageUpper)
    }
}
