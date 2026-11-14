import SwiftUI
import UniformTypeIdentifiers
import QCCore
import SynologyKit
import FnOSKit

struct ContainerListView: View {
    let model: ConnectionModel
    @State private var searchText = ""
    @State private var statusFilter = ContainerStatusFilter.all

    private var visibleContainers: [ManagedContainer] {
        model.containers.filter { statusFilter.matches($0, searchText: searchText) }
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            if !model.connected {
                ContentUnavailableView("尚未连接 NAS", systemImage: "network.slash",
                                       description: Text("连接设备后，即可查看容器及其最新状态。"))
            } else {
                Section {
                    Picker("容器状态", selection: $statusFilter) {
                        ForEach(ContainerStatusFilter.allCases, id: \.self) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("containerStatusFilter")
                }

                Section {
                    if model.containers.isEmpty {
                        ContentUnavailableView("暂无容器", systemImage: "shippingbox",
                                               description: Text("NAS 返回空容器列表。也可检查当前账号的容器管理权限。"))
                    } else if visibleContainers.isEmpty {
                        ContentUnavailableView("没有匹配的容器", systemImage: "magnifyingglass",
                                               description: Text("尝试其他名称、镜像或状态筛选。"))
                    } else {
                        ForEach(visibleContainers) { container in
                            NavigationLink {
                                DetailRoot { ContainerDetailView(model: model, containerID: container.id) }
                            } label: {
                                ContainerSummaryRow(container: container)
                            }
                            .accessibilityIdentifier("containerRow-\(container.id)")
                        }
                    }
                } header: {
                    Text("容器 · \(visibleContainers.count)")
                        .contentTransition(.numericText())
                }
            }
        }
        .animation(.snappy, value: visibleContainers)
        .animation(.snappy, value: model.busy)
        .navigationTitle("容器")
        .searchable(text: $searchText, prompt: "搜索名称或镜像")
        .keyboardType(.asciiCapable)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                RefreshButton(title: "刷新容器") { await model.refresh() }
                .disabled(!model.connected || model.busy)
                .accessibilityIdentifier("refreshContainers")
            }
        }
        .refreshable {
            guard model.connected, !model.busy else { return }
            await model.refresh()
        }
    }
}

struct ContainerDetailView: View {
    let model: ConnectionModel
    let containerID: String
    @State private var pendingAction: ContainerAction?

    // Keep only the identity in navigation state; refresh and actions replace the model's records.
    private var currentContainer: ManagedContainer? {
        model.containers.first { $0.id == containerID }
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            if !model.connected {
                ContentUnavailableView("连接已结束", systemImage: "network.slash",
                                       description: Text("重新连接 NAS 后，再查看最新状态。当前无法操作容器。"))
            } else if let container = currentContainer {
                Section {
                    ContainerSummaryRow(container: container)
                }
                Section("容器信息") {
                    // State and image are in the summary row above.
                    detailField("容器 ID", value: container.id, monospaced: true)
                    if let startedAt = container.startedAt, !startedAt.isEmpty {
                        detailField("最近启动时间", value: startedAt)
                    }
                    if model.configurationTarget(id: containerID) != nil {
                        NavigationLink {
                            ContainerConfigurationView(model: model, containerID: containerID)
                        } label: {
                            Label("查看端口和挂载", systemImage: "slider.horizontal.3")
                        }
                        .accessibilityIdentifier("containerConfiguration")
                    }
                }
                Section {
                    ForEach(ContainerAction.allCases, id: \.rawValue) { action in
                        Button(role: action == .start ? nil : .destructive) {
                            pendingAction = action
                        } label: {
                            Label(action.displayName, systemImage: actionIcon(action))
                        }
                        .disabled(!canPerform)
                        .accessibilityIdentifier("containerAction-\(action.rawValue)")
                    }
                } header: {
                    Text("管理")
                } footer: {
                    Text("操作前会再次确认目标。提交后重新读取 NAS 状态，请核对是否达到预期。")
                }
                Section("日志") {
                    if model.configurationTarget(id: containerID) != nil {
                        NavigationLink {
                            ContainerLogView(model: model, containerID: containerID)
                        } label: {
                            Label("查看容器日志", systemImage: "text.alignleft")
                        }
                        .accessibilityIdentifier("containerLogs")
                    } else {
                        Label("当前无法读取日志", systemImage: "text.alignleft")
                        Text("当前容器无法唯一识别。请刷新容器列表。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                ContentUnavailableView("容器已不在当前列表", systemImage: "shippingbox",
                                       description: Text("它可能已被删除或替换。返回容器列表并刷新后再查看。"))
            }
        }
        .animation(.snappy, value: model.busy)
        .sensoryFeedback(.impact, trigger: currentContainer?.state)
        .navigationTitle(currentContainer?.name ?? "容器详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                RefreshButton(title: "刷新状态") { await model.refresh() }
                .disabled(!model.connected || model.busy)
            }
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
            titleVisibility: .visible,
            presenting: pendingAction
        ) { action in
            Button("确认\(action.displayName)", role: action == .start ? nil : .destructive) {
                pendingAction = nil
                Task {
                    // Resolve again after confirmation; never send the record from an old list render.
                    guard let latest = currentContainer, canPerform else { return }
                    await model.perform(action, container: latest)
                }
            }
            .disabled(currentContainer == nil || !canPerform)
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: { action in
            Text(action == .start
                 ? "将启动当前 NAS 上的此容器。"
                 : "将\(action.displayName)当前 NAS 上的此容器，服务可能暂时中断。")
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { pendingAction = nil }
        }
        .onChange(of: currentContainer?.id) { _, id in
            if id == nil { pendingAction = nil }
        }
    }

    private var confirmationTitle: String {
        guard let action = pendingAction, let container = currentContainer else { return "确认容器操作" }
        return "\(action.displayName)「\(container.name)」？"
    }

    private var canPerform: Bool { model.connected && !model.busy }

    private func actionIcon(_ action: ContainerAction) -> String {
        switch action {
        case .start: "play"
        case .stop: "stop"
        case .restart: "arrow.clockwise"
        }
    }

    private func detailField(_ title: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(monospaced ? .footnote.monospaced() : .subheadline).textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}

private struct ContainerConfigurationView: View {
    let model: ConnectionModel
    let containerID: String
    @State private var configuration: ManagedContainerConfiguration?

    private var container: ManagedContainer? { model.configurationTarget(id: containerID) }

    var body: some View {
        List {
            OperationStatusView(model: model)
            if let container {
                Section {
                    Label(container.name, systemImage: "shippingbox")
                    Button {
                        Task { configuration = await model.loadConfiguration(containerID: containerID) }
                    } label: {
                        Label(configuration == nil ? "读取配置" : "刷新配置", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("loadContainerConfiguration")
                }
                if let configuration {
                    portsSection(configuration.ports)
                    mountsSection(configuration.mounts)
                }
            } else {
                ContentUnavailableView("当前无法读取配置", systemImage: "shippingbox",
                                       description: Text("请返回容器列表并刷新后重试。"))
            }
        }
        .animation(.snappy, value: configuration)
        .animation(.snappy, value: model.busy)
        .navigationTitle("容器配置")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: container?.name) { _, _ in configuration = nil }
    }

    private func portsSection(_ ports: [ContainerPortMapping]?) -> some View {
        Section("端口映射") {
            if let ports, !ports.isEmpty {
                ForEach(ports.indices, id: \.self) { index in
                    let port = ports[index]
                    HStack(alignment: .top, spacing: 12) {
                        IconBadge(symbol: "network", color: .blue)
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent("容器端口", value: [port.containerPort, port.transport].compactMap { $0 }.joined(separator: "/"))
                            if let hostPort = port.hostPort { LabeledContent("主机端口", value: hostPort) }
                            if let hostAddress = port.hostAddress { LabeledContent("绑定地址", value: hostAddress) }
                        }
                        .monospacedDigit()
                    }
                    .padding(.vertical, 4)
                    .textSelection(.enabled)
                }
            } else {
                Label(ports == nil ? "NAS 未返回端口映射信息。" : "没有端口映射。", systemImage: "network.slash")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func mountsSection(_ mounts: [ContainerMount]?) -> some View {
        Section("绑定挂载") {
            if let mounts, !mounts.isEmpty {
                ForEach(mounts.indices, id: \.self) { index in
                    let mount = mounts[index]
                    HStack(alignment: .top, spacing: 12) {
                        IconBadge(symbol: "externaldrive.fill", color: .indigo)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("NAS 路径").font(.caption).foregroundStyle(.secondary)
                            Text(mount.source).font(.subheadline)
                            Text("容器路径").font(.caption).foregroundStyle(.secondary)
                            Text(mount.destination).font(.subheadline)
                            if let readOnly = mount.readOnly {
                                Label(readOnly ? "只读" : "可读写", systemImage: readOnly ? "lock.fill" : "pencil")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(readOnly ? Color.orange : Color.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .textSelection(.enabled)
                }
            } else {
                Label(mounts == nil ? "NAS 未返回挂载信息。" : "没有绑定挂载。", systemImage: "externaldrive.badge.xmark")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct ContainerLogView: View {
    let model: ConnectionModel
    let containerID: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var loadedHistory: (target: Target, history: ContainerLogHistory)?
    @State private var searchText = ""
    @State private var streamFilter = ContainerLogStreamFilter.all
    @State private var pendingRequest: Request?
    @State private var liveRequest: UUID?
    @State private var liveStatus: String?
    @State private var exportDocument: ContainerLogExport?
    @State private var showsExporter = false
    @State private var showsExportError = false

    private struct Request: Equatable {
        let id = UUID()
        let offset: Int
    }

    private struct Target: Equatable {
        let vendor: NASVendor
        let connectionID: UUID
        let name: String
    }

    private var target: Target? {
        guard let vendor = model.activeVendor,
              let container = model.configurationTarget(id: containerID) else { return nil }
        return Target(vendor: vendor, connectionID: model.connectionID, name: container.name)
    }

    private var history: ContainerLogHistory? {
        guard let loadedHistory, loadedHistory.target == target else { return nil }
        return loadedHistory.history
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            if let target {
                Section {
                    Label(target.name, systemImage: "shippingbox")
                    Button {
                        pendingRequest = Request(offset: 0)
                        liveStatus = nil
                    } label: {
                        Label(history?.isLive == true ? "读取日志快照" : history == nil ? "读取日志" : "刷新日志",
                              systemImage: "arrow.clockwise")
                    }
                    .disabled(model.busy || pendingRequest != nil || liveRequest != nil)
                    .accessibilityIdentifier("loadContainerLogs")
                    if target.vendor == .fnos {
                        Button {
                            if liveRequest != nil {
                                stopLiveLogs()
                            } else {
                                liveStatus = "正在连接实时日志…"
                                liveRequest = UUID()
                            }
                        } label: {
                            Label(liveRequest == nil ? "开始实时日志" : "停止实时日志",
                                  systemImage: liveRequest == nil ? "waveform" : "stop.circle")
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .disabled(pendingRequest != nil)
                        .accessibilityIdentifier(liveRequest == nil ? "startFnLiveLogs" : "stopFnLiveLogs")
                        if let liveStatus {
                            Label(liveStatus, systemImage: "dot.radiowaves.left.and.right")
                                .symbolEffect(.variableColor.iterative, isActive: liveRequest != nil)
                                .font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("fnLiveLogStatus")
                        }
                    }
                } footer: {
                    if target.vendor == .synology {
                        Text("每次最多读取 \(ConnectionModel.recentLogLimit) 条，每条显示前 \(ContainerLogEntry.displayedTextLimit.formatted()) 字符。刷新后从最新一页开始。")
                    } else {
                        Text("实时日志的新消息显示在上方，停止后可读取快照。最多保留 \(ConnectionModel.logHistoryLimit) 行，每行显示前 \(ContainerLogEntry.displayedTextLimit.formatted()) 字符。")
                    }
                }
                if let history {
                    logEntries(history)
                } else if liveRequest == nil {
                    ContentUnavailableView("尚未读取日志", systemImage: "text.alignleft",
                                           description: Text("点击“读取日志”获取该容器的最近日志。"))
                }
            } else {
                ContentUnavailableView("当前无法读取日志", systemImage: "text.alignleft",
                                       description: Text("请确认已连接 NAS，并在容器列表中刷新后重试。"))
            }
        }
        .animation(.snappy, value: model.busy)
        .animation(.snappy, value: history == nil)
        .animation(.snappy, value: liveStatus)
        .navigationTitle("容器日志")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索已加载的日志正文")
        .keyboardType(.default)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .task(id: pendingRequest) { [pendingRequest] in
            guard let request = pendingRequest, self.pendingRequest == request, !Task.isCancelled else { return }
            defer { if self.pendingRequest == request { self.pendingRequest = nil } }
            guard let target,
                  let page = await model.loadLogs(containerID: containerID, offset: request.offset),
                  !Task.isCancelled, self.pendingRequest == request, self.target == target else { return }
            var updated = history ?? ContainerLogHistory()
            updated.merge(page, offset: request.offset)
            loadedHistory = (target, updated)
        }
        .task(id: liveRequest) { [liveRequest] in
            guard let request = liveRequest, request == self.liveRequest, let target,
                  target.vendor == .fnos, !Task.isCancelled else { return }
            await runLiveLogs(request, target: target)
        }
        .onChange(of: target) { _, _ in resetHistory() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { stopLiveLogs() }
        }
        .fileExporter(isPresented: $showsExporter, document: exportDocument, contentTypes: [.utf8PlainText],
                      defaultFilename: "container-logs") { result in
            exportDocument = nil
            if case .failure = result { showsExportError = true }
        } onCancellation: {
            exportDocument = nil
        }
        .alert("无法保存日志", isPresented: $showsExportError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查所选位置后重试。")
        }
        .onDisappear(perform: resetHistory)
    }

    private func runLiveLogs(_ request: UUID, target: Target) async {
        defer {
            if liveRequest == request { liveRequest = nil }
        }
        do {
            let events = try await model.followLogs(containerID: containerID, connectionID: target.connectionID)
            for try await event in events {
                guard liveRequest == request, self.target == target, !Task.isCancelled else { return }
                switch event {
                case .connected:
                    loadedHistory = (target, ContainerLogHistory(isLive: true))
                    liveStatus = "实时日志已连接"
                case .lines(let lines):
                    var updated = history ?? ContainerLogHistory(isLive: true)
                    updated.appendLiveLines(lines)
                    loadedHistory = (target, updated)
                }
            }
            guard liveRequest == request, self.target == target, !Task.isCancelled else { return }
            liveStatus = "实时日志连接已结束。"
        } catch {
            guard liveRequest == request, self.target == target, !Task.isCancelled else { return }
            liveStatus = "实时日志读取失败：\(error.localizedDescription)"
        }
    }

    private func stopLiveLogs() {
        guard liveRequest != nil else { return }
        liveRequest = nil
        liveStatus = "已停止实时日志。"
    }

    private func resetHistory() {
        loadedHistory = nil
        pendingRequest = nil
        liveRequest = nil
        liveStatus = nil
        searchText = ""
        streamFilter = .all
        showsExporter = false
        exportDocument = nil
    }

    @ViewBuilder
    private func logEntries(_ history: ContainerLogHistory) -> some View {
        let indices = history.visibleIndices(searchText: searchText, streamFilter: streamFilter)
        Section {
            LabeledContent("已加载", value: "\(history.entries.count) 条")
                .accessibilityIdentifier("containerLogEntries")
            if let total = history.total {
                LabeledContent("NAS 报告总数", value: "\(total) 条")
                Picker("输出流", selection: $streamFilter) {
                    ForEach(ContainerLogStreamFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.menu)
            }
            if history.isTruncated {
                Label(history.isLive ? "已达到实时日志行数上限，较早的日志已移出。" : "已达到快照读取上限，仅显示部分日志。",
                      systemImage: "ellipsis")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                exportDocument = ContainerLogExport(entries: indices.map { history.entries[$0] },
                                                    includesMetadata: history.total != nil)
                showsExporter = true
            } label: {
                Label("导出当前日志", systemImage: "square.and.arrow.up")
            }
            .disabled(indices.isEmpty)
            .accessibilityIdentifier("exportCurrentContainerLogs")
        }
        Section("日志内容") {
            if history.entries.isEmpty {
                ContentUnavailableView("暂无日志", systemImage: "text.alignleft")
            } else if indices.isEmpty {
                ContentUnavailableView("已加载日志中没有匹配项", systemImage: "magnifyingglass")
            }
            ForEach(indices.map { LogRow(id: history.firstEntryIndex + $0, entry: history.entries[$0]) }) { row in
                let entry = row.entry
                VStack(alignment: .leading, spacing: 8) {
                    if history.total != nil {
                        Text("\(entry.created) · \(entry.stream)")
                            .font(.caption)
                            .foregroundStyle(entry.stream.lowercased() == "stderr" ? Color.orange : Color.secondary)
                            .textSelection(.enabled)
                    }
                    Text(entry.presentedText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    if entry.text.count > ContainerLogEntry.displayedTextLimit {
                        Label("此条显示已截断", systemImage: "ellipsis")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        if history.total != nil && (history.hasOlder || history.entries.count >= ConnectionModel.logHistoryLimit) {
            Section {
                if history.hasOlder {
                    Button {
                        pendingRequest = Request(offset: history.entries.count)
                    } label: {
                        Label("加载更早的日志", systemImage: "arrow.down")
                    }
                    .disabled(model.busy || pendingRequest != nil)
                    .accessibilityIdentifier("loadOlderContainerLogs")
                } else {
                    Text("已达到此页面的 \(ConnectionModel.logHistoryLimit) 条上限。")
                }
            }
        }
        if history.total != nil && (history.hasOlder || history.entries.count > ConnectionModel.recentLogLimit) {
            Text("NAS 写入新日志时，翻页可能出现重复或遗漏。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private struct LogRow: Identifiable {
        let id: Int
        let entry: ContainerLogEntry
    }
}

@MainActor
struct ContainerLogHistory {
    private(set) var isLive = false
    private(set) var entries: [ContainerLogEntry] = []
    private(set) var total: Int?
    private(set) var isTruncated = false
    private(set) var firstEntryIndex = 0
    private var reachedEnd = false

    init(isLive: Bool = false) {
        self.isLive = isLive
    }

    var hasOlder: Bool {
        guard let total else { return false }
        return !reachedEnd && entries.count < min(total, ConnectionModel.logHistoryLimit)
    }

    func visibleIndices(searchText: String, streamFilter: ContainerLogStreamFilter) -> [Int] {
        let indices = entries.indices.filter { index in
            let entry = entries[index]
            return streamFilter.includes(entry.stream) && entry.matchesLogText(searchText)
        }
        return isLive ? Array(indices.reversed()) : indices
    }

    mutating func merge(_ page: ContainerLogResult, offset: Int) {
        guard offset == 0 || (hasOlder && offset == entries.count) else { return }
        if offset == 0 {
            firstEntryIndex = 0
            isLive = false
        }
        if page.total == nil {
            guard offset == 0 else { return }
            entries = Array(page.logs.suffix(ConnectionModel.logHistoryLimit))
            isTruncated = page.isTruncated || entries.count < page.logs.count
        } else {
            if offset == 0 { entries.removeAll() }
            let count = min(ConnectionModel.recentLogLimit, ConnectionModel.logHistoryLimit - offset)
            // shortcut: DSM's offset can shift as logs arrive, keep the raw offset until a stable cursor is available.
            entries.append(contentsOf: page.logs.prefix(count))
            isTruncated = false
        }
        total = page.total
        reachedEnd = page.logs.isEmpty
    }

    mutating func appendLiveLines(_ lines: [String]) {
        let limit = ConnectionModel.logHistoryLimit
        let removed = max(0, entries.count + lines.count - limit)
        if removed > 0 {
            entries.removeFirst(min(removed, entries.count))
            firstEntryIndex += removed
            isTruncated = true
        }
        entries.append(contentsOf: lines.suffix(limit).map {
            ContainerLogEntry(created: "", stream: "", text: String($0.prefix(ContainerLogEntry.displayedTextLimit + 1)))
        })
    }
}

struct ContainerLogExport: FileDocument {
    static let readableContentTypes: [UTType] = [.utf8PlainText]
    let data: Data

    init(entries: [ContainerLogEntry], includesMetadata: Bool) {
        let text = entries.map { entry in
            let prefix = includesMetadata ? "\(entry.created) · \(entry.stream)  " : ""
            return prefix + entry.presentedText + "\n"
        }.joined()
        data = Data(text.utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum ContainerLogStreamFilter: String, CaseIterable {
    case all = "全部"
    case stdout = "stdout"
    case stderr = "stderr"
    case other = "其他"

    func includes(_ stream: String) -> Bool {
        let value = stream.lowercased()
        switch self {
        case .all: return true
        case .stdout, .stderr: return value == rawValue
        case .other: return value != Self.stdout.rawValue && value != Self.stderr.rawValue
        }
    }
}

extension ContainerLogEntry {
    static let displayedTextLimit = 2_000

    var displayedText: String { String(text.prefix(Self.displayedTextLimit)) }
    var presentedText: String { text.isEmpty ? "（空日志行）" : displayedText }

    func matchesLogText(_ searchText: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || displayedText.localizedCaseInsensitiveContains(query)
    }
}

enum ContainerStatusFilter: String, CaseIterable {
    case all = "全部"
    case running = "运行"
    case stopped = "停止"
    case attention = "异常"

    func includes(_ state: String) -> Bool {
        switch self {
        case .all: true
        case .running: state.lowercased() == "running"
        case .stopped: ["stopped", "exited"].contains(state.lowercased())
        case .attention: ["error", "dead", "failed"].contains(state.lowercased())
        }
    }

    func matches(_ container: ManagedContainer, searchText: String) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return includes(container.state)
            && (query.isEmpty || container.name.localizedCaseInsensitiveContains(query)
                || container.image.localizedCaseInsensitiveContains(query))
    }
}

private struct ContainerSummaryRow: View {
    let container: ManagedContainer

    var body: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: "shippingbox.fill", color: container.stateColor)
            VStack(alignment: .leading, spacing: 6) {
                Text(container.name).font(.headline)
                Text(container.image).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                ContainerStateLabel(state: container.state)
            }
        }
        .padding(.vertical, 4)
    }
}

extension ManagedContainer {
    @MainActor var stateColor: Color { ContainerStateLabel(state: state).color }
}

struct ContainerStateLabel: View {
    let state: String

    private var isRunning: Bool { ContainerStatusFilter.running.includes(state) }
    private var isStopped: Bool { ContainerStatusFilter.stopped.includes(state) }
    private var isCreated: Bool { state.lowercased() == "created" }
    private var needsAttention: Bool { ContainerStatusFilter.attention.includes(state) }

    private var title: String {
        if isRunning { return "运行中" }
        if isStopped { return "已停止" }
        if isCreated { return "已创建" }
        return state
    }

    private var symbol: String {
        if isRunning { return "play.circle.fill" }
        if isStopped { return "stop.circle" }
        if isCreated { return "shippingbox" }
        if needsAttention { return "exclamationmark.triangle.fill" }
        return "questionmark.circle"
    }

    var color: Color { isRunning ? .green : (needsAttention ? .orange : .gray) }

    var body: some View {
        // Not a Label: inside a List row a Label takes the icon column and the separator inset.
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(title)
        }
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .contentTransition(.symbolEffect(.replace))
            .animation(.snappy, value: state)
    }
}
