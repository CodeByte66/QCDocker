import Foundation
import SwiftUI
import UniformTypeIdentifiers
import QCCore

struct ProjectListView: View {
    @Bindable var model: ConnectionModel
    let editCompose: () -> Void
    @State private var lastReadFailed = false

    private var showsReadFailure: Bool {
        lastReadFailed || model.message?.hasPrefix("读取项目列表失败：") == true
    }

    var body: some View {
        List {
            Section {
                Button(action: editCompose) {
                    HStack(spacing: 14) {
                        IconBadge(symbol: "doc.text.fill", color: .indigo)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("编辑 Compose 草稿").font(.headline).foregroundStyle(.primary)
                            Text("编辑或导入 YAML，创建并启动项目")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel("编辑 Compose 草稿")
                .accessibilityIdentifier("editComposeDraft")
            }

            if !model.connected {
                Section {
                    ContentUnavailableView(
                        showsReadFailure ? "项目读取失败" : "尚未连接 NAS",
                        systemImage: showsReadFailure ? "exclamationmark.triangle" : "externaldrive.badge.wifi",
                        description: Text(showsReadFailure ? "连接已结束，请重新登录后重试。" : "连接 NAS 后，可以读取 Compose 项目。")
                    )
                }
            } else {
                Section {
                    HStack(spacing: 12) {
                        IconBadge(symbol: "square.stack.3d.up.fill")
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Compose 项目").font(.headline)
                            Text(model.activeVendor?.rawValue ?? "NAS")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let projects = model.projects {
                            Text(projects.count, format: .number)
                                .font(.system(.title2, design: .rounded, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText(value: Double(projects.count)))
                                .accessibilityLabel("\(projects.count) 个项目")
                        }
                    }
                    .padding(.vertical, 4)
                    Button {
                        Task {
                            await model.loadProjects()
                            lastReadFailed = !model.connected
                        }
                    } label: {
                        Label(model.projects == nil ? "读取项目列表" : "刷新项目列表", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("loadProjects")
                } footer: {
                    Text("手动读取 NAS 返回的项目名称、状态和容器数量。")
                }

                if let projects = model.projects {
                    if projects.isEmpty {
                        Section {
                            ContentUnavailableView("暂无项目", systemImage: "square.stack.3d.up", description: Text("NAS 已返回空项目列表。"))
                        }
                    } else {
                        Section("项目列表") {
                            // The protocol does not guarantee a unique or stable project name.
                            ForEach(Array(projects.enumerated()), id: \.offset) { _, project in
                                NavigationLink {
                                    DetailRoot { ProjectDetailView(model: model, project: project) }
                                } label: {
                                    ProjectSummaryRow(project: project)
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        ContentUnavailableView("尚未读取项目", systemImage: "square.stack.3d.up", description: Text("点按“读取项目列表”获取当前 NAS 的项目。"))
                    }
                }
            }

            OperationStatusView(model: model)
        }
        .animation(.snappy, value: model.projects)
        .animation(.snappy, value: model.busy)
        .animation(.snappy, value: model.connected)
        .navigationTitle("项目")
        .refreshable {
            guard model.connected, !model.busy else { return }
            await model.loadProjects()
            lastReadFailed = !model.connected
        }
        .onChange(of: model.connected) { _, connected in
            if connected { lastReadFailed = false }
        }
    }
}

private struct ProjectSummaryRow: View {
    let project: ProjectSummary

    var body: some View {
        HStack(spacing: 12) {
            // Colour only hints at the state; the text keeps the NAS's raw value.
            IconBadge(symbol: "square.stack.3d.up.fill",
                      color: project.status.isEmpty ? .gray : ContainerStateLabel(state: project.status).color)
            VStack(alignment: .leading, spacing: 6) {
                Text(project.name).font(.headline)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { status; Spacer(minLength: 12); count }
                    VStack(alignment: .leading, spacing: 2) { status; count }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var status: some View {
        Text(project.status.isEmpty ? "状态未提供" : project.status)
    }

    private var count: some View {
        Label(project.containerCount.map { "\($0) 个容器" } ?? "容器数量未知", systemImage: "shippingbox")
            .labelStyle(.titleAndIcon).imageScale(.small)
    }
}

struct ComposeDraftView: View {
    let model: ConnectionModel
    @Binding var draft: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var confirmsImport = false
    @State private var showsImporter = false
    @State private var showsExporter = false
    @State private var isReadingFile = false
    @State private var fileError: String?
    @State private var projectName = ""
    @State private var parentDirectory = ""
    @State private var confirmation: DeploymentConfirmation?
    @State private var isDeploying = false
    @State private var showsDeploymentStatus = false
    @State private var lastDeploySucceeded = false

    private struct DeploymentConfirmation {
        let deployment: ComposeDeployment
        let connectionID: UUID
        let destination: String
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $draft)
                        .font(.system(.body, design: .monospaced))
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        // Leave room for the fields below in compact-height landscape.
                        .frame(minHeight: verticalSizeClass == .compact ? 140 : 260)
                        .accessibilityLabel("Compose YAML")
                        .accessibilityIdentifier("composeYAML")
                } header: {
                    Text("输入或粘贴 YAML")
                } footer: {
                    Text("草稿在本次打开 App 期间保留。需要留存时，请保存到「文件」。")
                }

                Section {
                    Button {
                        if draft.isEmpty { showsImporter = true }
                        else { confirmsImport = true }
                    } label: {
                        if isReadingFile { ProgressView("正在读取 YAML…") }
                        else { Label("从文件导入", systemImage: "folder") }
                    }
                    Button {
                        showsExporter = true
                    } label: {
                        Label("保存到文件", systemImage: "square.and.arrow.down")
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("文件")
                }

                Section {
                    if model.connected {
                        if let address = model.activeAddress {
                            HStack(spacing: 12) {
                                IconBadge(symbol: "externaldrive.fill")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.activeVendor?.rawValue ?? "NAS").font(.headline)
                                    Text(address).font(.subheadline).foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, 2)
                            .accessibilityElement(children: .combine)
                        }
                        TextField("项目名称", text: $projectName)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("composeProjectName")
                        TextField("NAS 父目录", text: $parentDirectory)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("composeParentDirectory")
                        Button(action: prepareDeployment) {
                            if isDeploying { ProgressView("正在部署…") }
                            else { Label("创建并启动项目", systemImage: "play.fill").fontWeight(.semibold) }
                        }
                        .disabled(model.busy || projectName.isEmpty || parentDirectory.isEmpty || draft.isEmpty)
                        .accessibilityIdentifier("deployCompose")
                    } else {
                        Label("连接 NAS 后可以创建并启动项目。", systemImage: "externaldrive.badge.wifi")
                            .foregroundStyle(.secondary)
                    }
                    if showsDeploymentStatus { OperationStatusView(model: model) }
                } header: {
                    Text("部署到 NAS")
                } footer: {
                    Text("在所填父目录下创建同名项目目录。使用可独立部署的 YAML，所引用的文件、目录和其他资源需已在 NAS 上准备好。")
                }
            }
            .disabled(isReadingFile || isDeploying)
            .animation(.snappy, value: model.connected)
            .animation(.snappy, value: model.busy)
            .animation(.snappy, value: showsDeploymentStatus)
            .sensoryFeedback(trigger: isDeploying) { wasDeploying, deploying in
                wasDeploying && !deploying ? (lastDeploySucceeded ? .success : .error) : nil
            }
            .navigationTitle("Compose 草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Label("完成", systemImage: "checkmark") }.disabled(isReadingFile || isDeploying)
                }
            }
            .confirmationDialog("导入后将替换当前草稿", isPresented: $confirmsImport, titleVisibility: .visible) {
                Button("选择 YAML 文件") { showsImporter = true }
                Button("取消", role: .cancel) {}
            }
            .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.yaml], onCompletion: importDraft)
            .fileExporter(isPresented: $showsExporter, document: ComposeYAML(text: draft),
                          contentType: .yaml, defaultFilename: "docker-compose") { result in
                if case .failure = result { fileError = "未能保存 YAML。请检查所选位置后重试。" }
            }
            .alert("无法继续", isPresented: Binding(
                get: { fileError != nil }, set: { if !$0 { fileError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(fileError ?? "")
            }
            .confirmationDialog("创建并启动项目？", isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            ), titleVisibility: .visible, presenting: confirmation) { request in
                Button("创建并启动") { startDeployment(request) }
                Button("取消", role: .cancel) {}
            } message: { request in
                Text("在 \(request.destination) 的 \(request.deployment.projectDirectory) 创建项目 \(request.deployment.name)。NAS 将按草稿配置创建并运行服务。")
            }
        }
        .interactiveDismissDisabled(isReadingFile || isDeploying)
    }

    private func prepareDeployment() {
        guard let destination = model.activeAddress, model.connected else { return }
        do {
            let deployment = try ComposeDeployment(name: projectName, directory: parentDirectory, yaml: draft)
            confirmation = DeploymentConfirmation(deployment: deployment, connectionID: model.connectionID,
                                                  destination: destination)
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func startDeployment(_ request: DeploymentConfirmation) {
        guard !isDeploying else { return }
        confirmation = nil
        isDeploying = true
        showsDeploymentStatus = true
        Task {
            defer { isDeploying = false }
            lastDeploySucceeded = await model.deployCompose(request.deployment, connectionID: request.connectionID)
        }
    }

    private func importDraft(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else {
            fileError = "未能读取文件。请选择本机或已下载的 YAML 文件后重试。"
            return
        }
        isReadingFile = true
        Task {
            defer { isReadingFile = false }
            do {
                draft = try await Task.detached { try ComposeYAML.read(from: url) }.value
            } catch let error as ComposeYAML.ReadError {
                fileError = error.localizedDescription
            } catch {
                fileError = "未能读取文件。请选择本机或已下载的 YAML 文件后重试。"
            }
        }
    }
}

struct ComposeYAML: FileDocument {
    static let readableContentTypes: [UTType] = [.yaml]
    static let maximumBytes = ComposeDeployment.maximumYAMLBytes
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw ReadError.fileType }
        text = try Self.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }

    static func read(from url: URL) throws -> String {
        guard ["yaml", "yml"].contains(url.pathExtension.lowercased()) else { throw ReadError.fileType }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<String, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            result = Result {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ReadError.fileType
                }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                var data = Data()
                while data.count <= maximumBytes,
                      let chunk = try file.read(upToCount: min(64 * 1_024, maximumBytes + 1 - data.count)),
                      !chunk.isEmpty {
                    data.append(chunk)
                }
                return try decode(data)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private static func decode(_ data: Data) throws -> String {
        guard data.count <= maximumBytes else { throw ReadError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw ReadError.encoding }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReadError.empty }
        return text
    }

    enum ReadError: LocalizedError, Equatable {
        case fileType, tooLarge, encoding, empty

        var errorDescription: String? {
            switch self {
            case .fileType: "请选择 .yaml 或 .yml 文件。"
            case .tooLarge: "YAML 文件不能超过 1 MB。"
            case .encoding: "请将 YAML 文件保存为 UTF-8 编码后再导入。"
            case .empty: "所选 YAML 文件没有内容。"
            }
        }
    }
}

private struct ProjectDetailView: View {
    @Bindable var model: ConnectionModel
    let project: ProjectSummary

    var body: some View {
        Form {
            if model.connected, model.projects?.contains(project) == true {
                Section {
                    HStack(spacing: 14) {
                        IconBadge(symbol: "square.stack.3d.up.fill",
                                  color: project.status.isEmpty ? .gray : ContainerStateLabel(state: project.status).color)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(project.name).font(.title3.weight(.semibold))
                            Text(project.status.isEmpty ? "状态未提供" : project.status)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
                Section {
                    LabeledContent("名称") {
                        Text(project.name).multilineTextAlignment(.trailing).textSelection(.enabled)
                    }
                    LabeledContent("状态", value: project.status.isEmpty ? "未提供" : project.status)
                    LabeledContent("容器数量", value: project.containerCount.map(String.init) ?? "未知")
                    LabeledContent("平台", value: model.activeVendor?.rawValue ?? "NAS")
                } header: {
                    Text("项目信息")
                } footer: {
                    Text("此处展示最近一次读取的项目摘要。项目状态保留 NAS 返回的原值。\n新项目可在“编辑 Compose 草稿”中部署；已有项目暂不支持编辑或删除。")
                }
            } else {
                ContentUnavailableView("项目数据已失效", systemImage: "square.stack.3d.up", description: Text("请返回项目列表，连接 NAS 后重新读取。"))
            }
        }
        .navigationTitle("项目详情")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AppSettingsView: View {
    @Bindable var model: ConnectionModel
    @State private var confirmForget = false
    @State private var confirmDisconnect = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "未知"
        guard let build = info?["CFBundleVersion"] as? String else { return release }
        return "\(release) (\(build))"
    }

    var body: some View {
        Form {
            Section("当前连接") {
                LabeledContent("状态") {
                    Label(model.connected ? "已连接" : "未连接", systemImage: "circle.fill")
                        .labelStyle(.titleAndIcon).imageScale(.small)
                        .foregroundStyle(model.connected ? .green : .secondary)
                        .contentTransition(.opacity)
                }
                if model.connected {
                    LabeledContent("平台", value: model.activeVendor?.rawValue ?? "NAS")
                    if let address = model.activeAddress {
                        LabeledContent("地址") {
                            Text(address).font(.subheadline).multilineTextAlignment(.trailing).textSelection(.enabled)
                        }
                    }
                    Button(role: .destructive) { confirmDisconnect = true } label: {
                        Label("退出当前连接", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                        .disabled(model.busy)
                        .accessibilityIdentifier("disconnectNAS")
                } else {
                    Label("在连接页面登录 NAS 后开始管理。", systemImage: "externaldrive.badge.wifi")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("记住账号密码", isOn: Binding(
                    get: { model.rememberCredentials },
                    set: { enabled in
                        if !enabled && model.hasSavedCredentials { confirmForget = true }
                        else { model.setRememberCredentials(enabled) }
                    }
                ))
                .disabled(model.busy)
                .accessibilityIdentifier("rememberCredentials")
                LabeledContent("本机登录记录") {
                    Text("\(model.savedConnections.count) 条")
                        .contentTransition(.numericText(value: Double(model.savedConnections.count)))
                }
                Button(role: .destructive) { confirmForget = true } label: {
                    Label("清除全部历史连接", systemImage: "trash")
                }
                    .disabled(model.busy || !model.hasSavedCredentials)
                    .accessibilityIdentifier("forgetCredentials")
            } header: {
                Text("登录与隐私")
            } footer: {
                Text("登录时选择记住账号密码，成功连接后会保存在本机钥匙串。不保存验证码，不会自动连接或通过 iCloud 同步。关闭此开关会清除全部历史连接。")
            }

            Section("功能支持") {
                supportRow("NAS 直连", detail: "群晖与飞牛，可填写完整地址连接。", symbol: "externaldrive.badge.wifi")
                supportRow("Compose 项目", detail: "编辑或导入 YAML，在已连接的 NAS 上创建并启动项目。", symbol: "square.stack.3d.up")
                supportRow("容器日志", detail: "群晖支持历史翻页和输出流筛选。飞牛提供实时订阅和手动快照。两者均可搜索已加载的正文。", symbol: "text.alignleft")
                supportRow("远程连接", detail: "在 App 内使用群晖 QuickConnect ID 或飞牛 FN ID 连接。", symbol: "network")
            }

            Section("关于") {
                LabeledContent("应用", value: "QCDocker")
                LabeledContent("版本", value: version)
            }

            OperationStatusView(model: model)
        }
        .animation(.snappy, value: model.connected)
        .animation(.snappy, value: model.savedConnections.count)
        .navigationTitle("设置")
        .confirmationDialog("清除全部历史连接？", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("清除全部", role: .destructive) { model.forgetCredentials() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(model.connected
                 ? "删除本机钥匙串记录并清空登录输入。当前 NAS 连接仍然保留。"
                 : "删除本机钥匙串记录并清空登录输入。下次连接需要重新填写。")
        }
        .confirmationDialog("退出当前连接？", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("退出连接", role: .destructive) { Task { await model.disconnect() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(model.hasSavedCredentials
                 ? "关闭当前 NAS 会话并清除页面数据。已保存在本机钥匙串的账号密码会保留。"
                 : "关闭当前 NAS 会话并清除页面数据与内存中的登录凭据。")
        }
    }

    private func supportRow(_ title: String, detail: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(symbol: symbol)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 3)
    }
}
