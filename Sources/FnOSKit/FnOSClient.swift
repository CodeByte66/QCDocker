// Independent implementation based on protocol descriptions, not copied vendor SDK code.
// Authentication/query reference: https://github.com/Timandes/pyfnos/blob/main/fnos/client.py
// Mutation fields: https://github.com/Muwei-TA/fnos-skill/blob/main/fnos/reference/dockermgr.md
// Real NAS compatibility must be verified separately from synthetic transport tests.
import Foundation
import QCCore
import CryptoKit

public enum FnOSError: Error, LocalizedError, Equatable {
    case invalidCredentials, invalidEndpoint, insecureConnection, notAuthenticated, invalidResponse, invalidOTP, otpRequired, otpSetupRequired, cryptoFailure, timeout, busy, unsupportedOperation, rejected(Int?)
    case containerResponseMismatch(String)
    case imageResponseMismatch(String), invalidImageRequest, imageAlreadyPresent, imagePullAlreadyExists
    case invalidLogContainerID, logAuthenticationUnavailable, logHTTPStatus(Int), logUnexpectedHTML, invalidLogResponse, logRequestFailed, logOpenTimeout
    case composeUploadUnavailable, composeDestinationExists, composeUploadRejected, composeDeploymentUnconfirmed
    case composeProjectChanged, composeProjectHasNoContainers, composeProjectActionUnconfirmed
    case composeStageFailed(String, Int?)
    public var errorDescription: String? {
        switch self {
        case .invalidCredentials: "用户名和密码不能为空。"
        case .invalidEndpoint: "飞牛地址必须是无凭据、无查询参数的 HTTP(S) 或 WS(S) 地址。"
        case .insecureConnection: "需要 HTTPS/WSS；仅在受信任网络中显式允许明文连接。"
        case .notAuthenticated: "请先登录飞牛 NAS。"
        case .invalidResponse: "飞牛返回了无法识别的响应。"
        case .containerResponseMismatch(let shape): "飞牛容器列表格式不兼容（仅字段类型）：\(shape)"
        case .imageResponseMismatch(let shape): "飞牛镜像响应格式不兼容：\(shape)"
        case .invalidImageRequest: "镜像仓库、标签或分页参数无效。"
        case .imageAlreadyPresent: "NAS 已有该标签的镜像，未重复拉取。"
        case .imagePullAlreadyExists: "NAS 已有同名镜像任务，请先核对任务状态；未重复拉取。"
        case .invalidLogContainerID: "容器 ID 无效，请刷新容器列表。"
        case .logAuthenticationUnavailable: "当前飞牛会话无法认证容器日志。"
        case .logHTTPStatus(let status): "飞牛日志接口返回 HTTP \(status)。"
        case .logUnexpectedHTML: "飞牛日志接口返回了网页。请检查登录状态后重试。"
        case .invalidLogResponse: "飞牛日志接口没有返回文本日志。"
        case .logRequestFailed: "无法读取飞牛容器日志，请检查连接后重试。"
        case .logOpenTimeout: "飞牛实时日志连接超时，请检查网络后重试。"
        case .composeUploadUnavailable: "当前飞牛会话无法上传 Compose 文件。"
        case .composeDestinationExists: "NAS 上已存在同名项目或文件，请更换项目名。"
        case .composeUploadRejected: "飞牛未确认 Compose 文件上传完成。"
        case .composeDeploymentUnconfirmed: "飞牛尚未确认本次项目的容器全部运行。请在 NAS 上核对，避免重复部署。"
        case .composeProjectChanged: "飞牛项目标识或容器列表已变更，请刷新项目后重试。"
        case .composeProjectHasNoContainers: "此 Compose 项目没有已创建的容器。"
        case .composeProjectActionUnconfirmed: "飞牛尚未确认该项目的全部容器已达到目标状态。"
        case .composeStageFailed(let stage, let code):
            "飞牛 Compose 部署在\(stage)阶段未完成\(code.map { "（错误码：\($0)）" } ?? "")。目录或项目可能已创建，请先在 NAS 上核对。"
        case .invalidOTP: "验证码必须是 6 位数字。"
        case .otpRequired: "请输入飞牛两步验证码后重新登录。"
        case .otpSetupRequired: "请先在飞牛管理界面完成两步验证绑定。"
        case .cryptoFailure: "飞牛认证加密失败。"
        case .timeout: "飞牛请求超时，连接已关闭；请重新登录。"
        case .busy: "另一项飞牛请求仍在进行。"
        case .unsupportedOperation: "飞牛启停协议尚未完成取证验证，本版本不会发送猜测的操作请求。"
        case .rejected(let code): "飞牛拒绝请求（错误码：\(code.map(String.init) ?? "未知")）。"
        }
    }
}

enum FnOSListStream: Sendable { case containers, images, composeAction, files }

protocol FnOSTransport: Sendable {
    func exchange(_ message: String, matching requestID: String, collecting: FnOSListStream?) async throws -> Data
    func close() async
}

public actor FnOSClient {
    private let endpoint: URL
    private let allowInsecureHTTP: Bool
    private let readLogSnapshot: @Sendable (URLRequest) async throws -> FnOSContainerLogSnapshot
    private let uploadCompose: @Sendable (URLRequest) async throws -> Void
    private let readCompose: @Sendable (URLRequest, Int) async throws -> Data
    private var transport: (any FnOSTransport)?
    private var secret: Data?
    private var logToken: String?
    private weak var liveLogs: FnOSLiveLogConnection?
    private var busy = false

    public init(endpoint: URL, allowInsecureHTTP: Bool = false) {
        self.endpoint = endpoint
        self.allowInsecureHTTP = allowInsecureHTTP
        readLogSnapshot = FnOSContainerLogSnapshot.read
        uploadCompose = FnOSComposeUpload.send
        readCompose = FnOSComposeUpload.read
    }

    init(endpoint: URL, transport: any FnOSTransport,
         readLogSnapshot: @escaping @Sendable (URLRequest) async throws -> FnOSContainerLogSnapshot = FnOSContainerLogSnapshot.read,
         uploadCompose: @escaping @Sendable (URLRequest) async throws -> Void = FnOSComposeUpload.send,
         readCompose: @escaping @Sendable (URLRequest, Int) async throws -> Data = FnOSComposeUpload.read) {
        self.endpoint = endpoint
        self.allowInsecureHTTP = false
        self.transport = transport
        self.readLogSnapshot = readLogSnapshot
        self.uploadCompose = uploadCompose
        self.readCompose = readCompose
    }

    public func login(username: String, password: String, otp: String? = nil) async throws {
        guard !busy else { throw FnOSError.busy }
        busy = true
        defer { busy = false }
        liveLogs?.cancel()
        liveLogs = nil
        secret = nil
        logToken = nil
        do {
            guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !password.isEmpty else { throw FnOSError.invalidCredentials }
            if let otp, !Self.validOTP(otp) { throw FnOSError.invalidOTP }
            if transport == nil {
                transport = WebSocketTransport(url: try Self.websocketURL(endpoint, allowInsecureHTTP: allowInsecureHTTP))
            }
            let handshake = try await exchange(["req": "util.crypto.getRSAPub"], handshake: true)
            guard let pem = handshake["pub"] as? String, let si = handshake["si"] as? String else { throw FnOSError.invalidResponse }
            let device = UUID().uuidString.lowercased()
            var payload: [String: Any] = ["req": "user.login", "user": username, "password": password,
                "stay": false, "deviceType": "Browser", "deviceName": "QCDocker-iOS", "did": device, "si": si]
            var authenticated = try await encryptedExchange(payload, pem: pem)
            if authenticated.response["token"] == nil {
                if authenticated.response["isTwofaEnforced"] as? Bool == true,
                   authenticated.response["isBindTwofaSecret"] as? Bool == false { throw FnOSError.otpSetupRequired }
                guard authenticated.response["isBindTwofaSecret"] as? Bool == true,
                      authenticated.response["isTrustedDevice"] as? Bool == false,
                      let access = authenticated.response["accessToken"] as? String else { throw FnOSError.invalidResponse }
                guard let otp else { throw FnOSError.otpRequired }
                payload = ["req": "user.2fa.loginVerify", "code": otp, "isTrustedDevice": false,
                    "accessToken": access, "stay": 0, "deviceName": "QCDocker-iOS", "deviceType": "Browser", "did": device, "si": si]
                authenticated = try await encryptedExchange(payload, pem: pem)
            }
            guard let token = authenticated.response["token"] as? String, !token.isEmpty,
                  let encoded = authenticated.response["secret"] as? String,
                  let encrypted = Data(base64Encoded: encoded) else { throw FnOSError.invalidResponse }
            let decoded = try FnOSCrypto.aes(encrypted, key: authenticated.key, iv: authenticated.iv, encrypt: false)
            guard !decoded.isEmpty else { throw FnOSError.invalidResponse }
            secret = decoded
            logToken = token
        } catch {
            await reset()
            throw error
        }
    }

    public func containers() async throws -> [ManagedContainer] {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        do {
            let response = try await exchange(["req": "appcgi.dockermgr.containerList", "all": true], signed: true, collecting: .containers)
            do { return try Self.decodeContainers(response) }
            catch { throw FnOSError.containerResponseMismatch("container-rows: " + Self.containerResponseShape(response)) }
        } catch {
            await reset()
            if error as? FnOSError == .invalidResponse { throw FnOSError.containerResponseMismatch("transport-envelope: invalid JSON or request ID type") }
            throw error
        }
    }

    public func projects() async throws -> [FnOSProject] {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        do {
            let response = try await exchange(["req": "appcgi.dockermgr.composeList"], signed: true)
            return try Self.decodeProjects(response)
        } catch {
            await reset()
            throw error
        }
    }

    public func projectContainers(name: String, configFile: String) async throws -> [ManagedContainer] {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        do {
            return try await verifiedProjectContainers(name: name, configFile: configFile)
        } catch FnOSError.composeProjectChanged {
            throw FnOSError.composeProjectChanged
        } catch FnOSError.rejected(let code) {
            throw FnOSError.rejected(code)
        } catch {
            await reset()
            throw error
        }
    }

    public func performProject(_ action: ComposeProjectAction, name: String, configFile: String) async throws {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        do {
            let before = try await verifiedProjectContainers(name: name, configFile: configFile)
            guard !before.isEmpty else { throw FnOSError.composeProjectHasNoContainers }
            let ids = Set(before.map(\.id))
            let unstarted = Set(before.filter { $0.state.lowercased() == "created" }.map(\.id))
            func reachedTarget(_ members: [ManagedContainer]) -> Bool {
                members.allSatisfy { member in
                    let state = member.state.lowercased()
                    switch action {
                    case .start: return state == "running"
                    case .stop:
                        // A never-started member can stay created while Compose stops its siblings.
                        return ["exited", "stopped"].contains(state) || (state == "created" && unstarted.contains(member.id))
                    }
                }
            }
            if reachedTarget(before) { return }
            try Task.checkCancellation()
            let method = action == .start ? "composeStart" : "composeStop"
            _ = try await exchange(["req": "appcgi.dockermgr." + method, "project_name": name],
                                   signed: true, collecting: .composeAction)
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                let after = try await verifiedProjectContainers(name: name, configFile: configFile)
                guard Set(after.map(\.id)) == ids else { throw FnOSError.composeProjectChanged }
                if reachedTarget(after) { return }
            }
            throw FnOSError.composeProjectActionUnconfirmed
        } catch let error as FnOSError where [.composeProjectChanged, .composeProjectHasNoContainers,
                                             .composeProjectActionUnconfirmed].contains(error) {
            throw error
        } catch FnOSError.rejected(let code) {
            throw FnOSError.rejected(code)
        } catch {
            // The native command has no idempotency key. Leave a lost reply to explicit readback.
            await reset()
            throw error
        }
    }

    private func verifiedProjectContainers(name: String, configFile: String) async throws -> [ManagedContainer] {
        guard name.range(of: #"\A[a-z0-9][a-z0-9_-]*\z"#, options: .regularExpression) != nil,
              let path = FnOSProjectMembership.canonicalPath(configFile) else {
            throw FnOSError.composeProjectChanged
        }
        func verifyIdentity() async throws -> FnOSProject {
            let reply = try await exchange(["req": "appcgi.dockermgr.composeList"], signed: true)
            return try FnOSProjectMembership.verify(try Self.decodeProjects(reply), name: name, path: path)
        }
        _ = try await verifyIdentity()
        let response = try await exchange(["req": "appcgi.dockermgr.composeContainers", "project_name": name], signed: true)
        let members = try FnOSProjectMembership.decode(response, name: name)
        // The native roster and commands accept only the name. Recheck the stored path after the roster read.
        let project = try await verifyIdentity()
        guard project.totalContainers == members.count else { throw FnOSError.composeProjectChanged }
        return members
    }

    public func deployCompose(name: String, directory: String, yaml: String) async throws {
        let deployment = try ComposeDeployment(name: name, directory: directory, yaml: yaml)
        guard FnOSComposeUpload.isVolumePath(deployment.directory) else { throw ComposeDeployment.InputError.directory }
        guard !busy else { throw FnOSError.busy }
        guard let secret else { throw FnOSError.notAuthenticated }
        guard let logToken, FnOSComposeUpload.isHeaderToken(logToken) else { throw FnOSError.composeUploadUnavailable }
        let origin = try Self.validatedEndpoint(endpoint, allowInsecureHTTP: allowInsecureHTTP)
        busy = true
        defer { busy = false }

        let projectPath = deployment.projectDirectory
        let file = FnOSComposeUpload.filename
        let fullPath = projectPath + "/" + file
        let list = ["req": "appcgi.dockermgr.composeList"]
        var stage = "检查项目"
        do {
            let before = try Self.decodeProjects(await exchange(list, signed: true))
            guard !before.contains(where: { $0.name == deployment.name }) else { throw FnOSError.composeDestinationExists }
            stage = "检查目录"
            let siblings = try await exchange(["req": "file.ls", "path": deployment.directory], signed: true, collecting: .files)
            guard let entries = siblings["rsp"] as? [[String: Any]], entries.allSatisfy({ $0["name"] is String }) else {
                throw FnOSError.invalidResponse
            }
            guard !entries.contains(where: { $0["name"] as? String == deployment.name }) else {
                throw FnOSError.composeDestinationExists
            }
            stage = "创建目录"
            _ = try await exchange(["req": "file.mkdir", "path": projectPath], signed: true)
            stage = "上传 YAML"
            let data = Data(deployment.yaml.utf8)
            let check = try await exchange(["req": "file.checkUpload", "path": fullPath, "size": data.count, "overwrite": 0], signed: true)
            let uploadName = try FnOSComposeUpload.freshUploadName(check)
            let request = try FnOSComposeUpload.request(origin: origin, folder: projectPath, uploadName: uploadName, data: data, token: logToken, secret: secret)
            try await uploadCompose(request)
            let fileCheck = try await exchange(["req": "appcgi.dockermgr.composeExistingFile", "folder": projectPath], signed: true)
            try FnOSComposeUpload.confirmFile(fileCheck, path: fullPath)
            let download = try await exchange(["req": "file.download", "files": [fullPath]], signed: true, collecting: .composeAction)
            let verification = try FnOSComposeUpload.readRequest(origin: origin, response: download, token: logToken)
            guard try await readCompose(verification, data.count) == data else { throw FnOSError.composeUploadRejected }
            stage = "创建项目"
            _ = try await exchange(["req": "appcgi.dockermgr.composeCreate", "auto_build": false,
                                    "folder": projectPath, "file": file, "project_name": deployment.name], signed: true)
            stage = "核对新项目"
            _ = try FnOSComposeUpload.verifyProject(await exchange(list, signed: true), name: deployment.name, file: fullPath)
            stage = "启动项目"
            _ = try await exchange(["req": "appcgi.dockermgr.composeBuild", "project_name": deployment.name], signed: true, collecting: .composeAction)
            stage = "核对运行状态"
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                let project = try FnOSComposeUpload.verifyProject(await exchange(list, signed: true), name: deployment.name, file: fullPath)
                if project.status.lowercased() == "ready", project.totalContainers > 0,
                   project.runningContainers == project.totalContainers { return }
                if ["failed", "error"].contains(project.status.lowercased()) { break }
            }
            throw FnOSError.composeDeploymentUnconfirmed
        } catch FnOSError.composeDestinationExists where stage == "检查项目" || stage == "检查目录" {
            throw FnOSError.composeDestinationExists
        } catch FnOSError.rejected(17) where stage == "创建目录" {
            throw FnOSError.composeDestinationExists
        } catch {
            let code: Int?
            let failure = error as? FnOSError
            switch failure {
            case .rejected(let rejected): code = rejected
            case .composeDeploymentUnconfirmed where stage == "核对运行状态":
                throw FnOSError.composeDeploymentUnconfirmed
            case .composeUploadRejected, .composeDeploymentUnconfirmed:
                code = nil
            default:
                await reset()
                code = nil
            }
            throw FnOSError.composeStageFailed(stage, code)
        }
    }

    public func configuration(containerID: String) async throws -> ManagedContainerConfiguration {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        guard !containerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FnOSError.invalidResponse }
        busy = true
        defer { busy = false }
        do {
            let response = try await exchange(["req": "appcgi.dockermgr.containerInspect", "containerId": containerID], signed: true)
            return try FnOSContainerConfiguration.decode(response, matching: containerID)
        } catch {
            await reset()
            throw error
        }
    }

    public func logs(containerID: String) async throws -> FnOSContainerLogSnapshot {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        guard let logToken else { throw FnOSError.logAuthenticationUnavailable }
        let origin = try Self.validatedEndpoint(endpoint, allowInsecureHTTP: allowInsecureHTTP)
        let request = try FnOSContainerLogSnapshot.request(origin: origin, containerID: containerID, token: logToken)
        busy = true
        defer { busy = false }
        do {
            return try await readLogSnapshot(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as FnOSError {
            throw error
        } catch {
            throw FnOSError.logRequestFailed
        }
    }

    public func followLogs(containerID: String) throws -> AsyncThrowingStream<FnOSLiveLogEvent, Error> {
        guard secret != nil else { throw FnOSError.notAuthenticated }
        guard let logToken else { throw FnOSError.logAuthenticationUnavailable }
        let origin = try Self.validatedEndpoint(endpoint, allowInsecureHTTP: allowInsecureHTTP)
        let request = try FnOSContainerLogSnapshot.request(origin: origin, containerID: containerID, token: logToken, follow: true)
        liveLogs?.cancel()
        let connection = FnOSLiveLogConnection(request: request)
        liveLogs = connection
        return AsyncThrowingStream(unfolding: { try await connection.next() })
    }

    public func images() async throws -> [FnOSImage] {
        try await imageQuery(["req": "appcgi.dockermgr.imageList"], collecting: .images, decode: FnOSImageDecoder.images)
    }

    public func searchImages(keyword: String, page: Int = 1, pageSize: Int = 20) async throws -> FnOSRegistryPage {
        guard page > 0, (1...100).contains(pageSize), keyword.utf8.count <= 256,
              !keyword.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw FnOSError.invalidImageRequest }
        return try await imageQuery(["req": "appcgi.dockermgr.registryHubRepoList", "key": keyword,
                                     "page": page, "pageSize": pageSize], decode: FnOSImageDecoder.repositories)
    }

    public func imageTags(repository: String) async throws -> [String] {
        guard FnOSImageDecoder.validRepository(repository) else { throw FnOSError.invalidImageRequest }
        return try await imageQuery(["req": "appcgi.dockermgr.registryHubTagList", "repo": repository], decode: FnOSImageDecoder.tags)
    }

    /// Checks existing images/tasks, then submits one anonymous pull. Success means accepted only.
    public func startImagePull(repository: String, tag: String) async throws -> FnOSImagePullRequest {
        guard FnOSImageDecoder.validRepository(repository), FnOSImageDecoder.validTag(tag) else { throw FnOSError.invalidImageRequest }
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        let request = FnOSImagePullRequest(repository: repository, tag: tag)
        do {
            let images = try FnOSImageDecoder.images(await exchange(["req": "appcgi.dockermgr.imageList"], signed: true, collecting: .images))
            guard !images.contains(where: { $0.repoTags.contains(request.reference) }) else { throw FnOSError.imageAlreadyPresent }
            let tasks = try FnOSImageDecoder.downloads(await exchange(["req": "appcgi.dockermgr.imageDownloadList"], signed: true))
            guard !tasks.contains(where: { $0.name == request.reference }) else { throw FnOSError.imagePullAlreadyExists }
            _ = try await exchange(["req": "appcgi.dockermgr.imagePull", "fromImage": repository, "tag": tag], signed: true)
            return request
        } catch {
            if error as? FnOSError != .imageAlreadyPresent && error as? FnOSError != .imagePullAlreadyExists { await reset() }
            throw error
        }
    }

    /// One read-only status check. Callers impose their own overall polling deadline; no pull is replayed.
    public func imagePullStatus(for request: FnOSImagePullRequest) async throws -> FnOSImagePullStatus {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        do {
            let tasks = try FnOSImageDecoder.downloads(await exchange(["req": "appcgi.dockermgr.imageDownloadList"], signed: true))
            let matching = tasks.filter { $0.name == request.reference }
            guard matching.count <= 1 else { throw FnOSError.invalidResponse }
            if let task = matching.first {
                guard task.action == 0 else { return .unknown(task) }
                switch task.status {
                case 0: return .downloading(task)
                case -1, -2, -3: return .failed(task)
                default: return .unknown(task)
                }
            }
            let images = try FnOSImageDecoder.images(await exchange(["req": "appcgi.dockermgr.imageList"], signed: true, collecting: .images))
            if let image = images.first(where: { $0.repoTags.contains(request.reference) }) { return .available(image) }
            return .pending
        } catch {
            await reset()
            throw error
        }
    }

    private func imageQuery<Value: Sendable>(_ fields: [String: Any], collecting: FnOSListStream? = nil,
                                             decode: ([String: Any]) throws -> Value) async throws -> Value {
        guard !busy else { throw FnOSError.busy }
        guard secret != nil else { throw FnOSError.notAuthenticated }
        busy = true
        defer { busy = false }
        let isRegistry = fields["req"] as? String == "appcgi.dockermgr.registryHubRepoList"
        do {
            let response = try await exchange(fields, signed: true, collecting: collecting)
            do { return try decode(response) }
            catch FnOSError.invalidResponse where isRegistry {
                throw FnOSError.imageResponseMismatch("registry-rows: " + FnOSImageDecoder.registryShape(response))
            }
        } catch {
            await reset()
            if isRegistry, error as? FnOSError == .invalidResponse {
                throw FnOSError.imageResponseMismatch("registry-transport-envelope: invalid JSON or request ID type")
            }
            throw error
        }
    }

    public func perform(_ action: ContainerAction, on container: ManagedContainer) async throws {
        guard secret != nil else { throw FnOSError.notAuthenticated }
        guard !busy else { throw FnOSError.busy }
        guard !container.id.isEmpty else { throw FnOSError.invalidResponse }
        busy = true
        defer { busy = false }
        let method: String
        switch action {
        case .start: method = "containerStart"
        case .stop: method = "containerStop"
        case .restart: method = "containerRestart"
        }
        do {
            _ = try await exchange(["req": "appcgi.dockermgr." + method, "containerId": container.id], signed: true)
        } catch {
            await reset()
            throw error
        }
    }

    public func logout() async throws {
        guard !busy else { throw FnOSError.busy }
        await reset()
    }

    private func reset() async {
        liveLogs?.cancel()
        liveLogs = nil
        secret = nil
        logToken = nil
        await transport?.close()
        transport = nil
    }

    private func encryptedExchange(_ payload: [String: Any], pem: String) async throws -> (response: [String: Any], key: Data, iv: Data) {
        var payload = payload
        let id = Self.requestID()
        payload["reqid"] = id
        let key = try FnOSCrypto.random(count: 32)
        let iv = try FnOSCrypto.random(count: 16)
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let encrypted: [String: String] = ["req": "encrypted", "iv": iv.base64EncodedString(),
            "rsa": try FnOSCrypto.rsa(key, pem: pem).base64EncodedString(),
            "aes": try FnOSCrypto.aes(data, key: key, iv: iv, encrypt: true).base64EncodedString()]
        guard let transport else { throw FnOSError.notAuthenticated }
        let message = String(decoding: try JSONSerialization.data(withJSONObject: encrypted, options: [.sortedKeys]), as: UTF8.self)
        let result = try await transport.exchange(message, matching: id, collecting: nil)
        return (try Self.response(result, matching: id), key, iv)
    }

    private func exchange(_ fields: [String: Any], signed: Bool = false, handshake: Bool = false, collecting: FnOSListStream? = nil) async throws -> [String: Any] {
        guard let transport else { throw FnOSError.notAuthenticated }
        var fields = fields
        let id = Self.requestID()
        fields["reqid"] = id
        let bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        var message = String(decoding: bytes, as: UTF8.self)
        if signed {
            guard let secret else { throw FnOSError.notAuthenticated }
            message = Self.signedMessage(bytes, secret: secret)
        }
        let received = try await transport.exchange(message, matching: id, collecting: collecting)
        do { return try Self.response(received, matching: id, handshake: handshake) }
        catch FnOSError.invalidResponse where fields["req"] as? String == "appcgi.dockermgr.containerList" {
            let object = (try? JSONSerialization.jsonObject(with: received)) as? [String: Any] ?? [:]
            throw FnOSError.containerResponseMismatch("response-envelope: " + Self.containerResponseShape(object))
        }
        catch FnOSError.invalidResponse where fields["req"] as? String == "appcgi.dockermgr.registryHubRepoList" {
            let object = (try? JSONSerialization.jsonObject(with: received)) as? [String: Any] ?? [:]
            throw FnOSError.imageResponseMismatch("registry-response-envelope: " + FnOSImageDecoder.registryShape(object))
        }
    }

    static func requestID() -> String {
        String(Int64(Date().timeIntervalSince1970 * 1000)) + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }
    static func validOTP(_ value: String) -> Bool { value.count == 6 && value.utf8.allSatisfy { (48...57).contains($0) } }
    static func signedMessage(_ bytes: Data, secret: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: secret))).base64EncodedString() + String(decoding: bytes, as: UTF8.self)
    }
    static func response(_ data: Data, matching id: String, handshake: Bool = false) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["reqid"] as? String == id else { throw FnOSError.invalidResponse }
        if let result = object["result"] as? String {
            guard result == "succ" else { throw FnOSError.rejected((object["errno"] as? NSNumber)?.intValue) }
        } else if !handshake || object["result"] != nil || object["pub"] as? String == nil { throw FnOSError.invalidResponse }
        return object
    }
    // Only fixed protocol fields and their types are reported; never names, tokens, or arbitrary keys.
    static func containerResponseShape(_ response: [String: Any]) -> String {
        func type(_ value: Any?) -> String {
            guard let value else { return "missing" }
            if value is NSNull { return "null" }
            if let string = value as? String { return string.isEmpty ? "empty-string" : "string" }
            if let array = value as? [Any] { return "array(\(array.count))" }
            if value is [String: Any] { return "object" }
            if value is NSNumber { return "number/bool" }
            return "other"
        }
        var parts = ["reqid", "result", "rsp", "data"].map { "\($0)=\(type(response[$0]))" }
        if let rows = response["rsp"] as? [[String: Any]] {
            // shortcut: report only the first three rows; target the failing row if a larger list needs diagnosis.
            for (index, row) in rows.prefix(3).enumerated() {
                parts += ["Id", "Names", "Image", "State"].map { "rsp[\(index)].\($0)=\(type(row[$0]))" }
                if let names = row["Names"] as? [Any] { parts.append("Names.first=\(type(names.first))") }
            }
        }
        return parts.joined(separator: "; ")
    }
    static func decodeContainers(_ response: [String: Any]) throws -> [ManagedContainer] {
        guard let rows = response["rsp"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        return try rows.map { row in
            guard let id = row["Id"] as? String, !id.isEmpty,
                  let names = row["Names"] as? [String], let name = names.first,
                  let image = row["Image"] as? String, let state = row["State"] as? String else { throw FnOSError.invalidResponse }
            return ManagedContainer(id: id, name: name.hasPrefix("/") ? String(name.dropFirst()) : name, image: image, state: state)
        }
    }
    static func decodeProjects(_ response: [String: Any]) throws -> [FnOSProject] {
        // The native Compose query treats an absent/null rsp in a successful reply as empty.
        // Unlike containerList, it uses the ordinary single-response query, not a stream.
        if response["rsp"] == nil || response["rsp"] is NSNull {
            guard response["result"] as? String == "succ" else { throw FnOSError.invalidResponse }
            return []
        }
        guard let rows = response["rsp"] as? [[String: Any]] else { throw FnOSError.invalidResponse }
        do {
            let projects = try JSONDecoder().decode([FnOSProject].self, from: JSONSerialization.data(withJSONObject: rows))
            guard projects.allSatisfy({ !$0.name.isEmpty && $0.totalContainers >= 0 &&
                ($0.runningContainers.map { $0 >= 0 } ?? true) &&
                ($0.exitedContainers.map { $0 >= 0 } ?? true)
            }) else { throw FnOSError.invalidResponse }
            return projects
        } catch {
            throw FnOSError.invalidResponse
        }
    }
    static func websocketURL(_ endpoint: URL, allowInsecureHTTP: Bool) throws -> URL {
        var components = try validatedEndpoint(endpoint, allowInsecureHTTP: allowInsecureHTTP)
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = "/websocket"
        components.queryItems = [URLQueryItem(name: "type", value: "main")]
        guard let url = components.url else { throw FnOSError.invalidEndpoint }
        return url
    }

    private static func validatedEndpoint(_ endpoint: URL, allowInsecureHTTP: Bool) throws -> URLComponents {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "/"].contains(components.path), let scheme = components.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else { throw FnOSError.invalidEndpoint }
        if let port = components.port, !(1...65535).contains(port) { throw FnOSError.invalidEndpoint }
        let secure = ["https", "wss"].contains(scheme)
        guard secure || allowInsecureHTTP else { throw FnOSError.insecureConnection }
        components.scheme = secure ? "https" : "http"
        return components
    }
}
