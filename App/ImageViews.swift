import SwiftUI
import QCCore

struct ImageHomeView: View {
    let model: ConnectionModel
    @State private var searchText = ""

    private var filteredImages: [ManagedImage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model.images ?? []).filter { image in
            query.isEmpty || image.id.localizedCaseInsensitiveContains(query)
                || image.repoTags.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            ImagePullTaskSection(model: model)
            Section {
                NavigationLink {
                    DetailRoot { ImageMarketplaceView(model: model) }
                } label: {
                    HStack(spacing: 14) {
                        IconBadge(symbol: "square.grid.2x2.fill")
                        VStack(alignment: .leading, spacing: 5) {
                            Text("镜像市场").font(.headline)
                            Text("搜索镜像仓库与版本标签")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if !model.connected {
                ContentUnavailableView("尚未连接 NAS", systemImage: "network.slash",
                                       description: Text("连接设备后，即可读取已下载到 NAS 的镜像。"))
            } else {
                Section {
                    HStack {
                        Label("本地镜像", systemImage: "externaldrive")
                            .font(.headline)
                        Spacer()
                        if let images = model.images {
                            Text("\(images.count) 个").font(.subheadline).foregroundStyle(.secondary)
                                .contentTransition(.numericText(value: Double(images.count)))
                        }
                    }
                    if let images = model.images {
                        if images.isEmpty {
                            ContentUnavailableView("暂无本地镜像", systemImage: "cube.transparent",
                                                   description: Text("NAS 已返回空镜像列表。"))
                        } else if filteredImages.isEmpty {
                            ContentUnavailableView("没有匹配的镜像", systemImage: "magnifyingglass",
                                                   description: Text("尝试其他仓库名称、标签或镜像 ID。"))
                        } else {
                            ForEach(filteredImages, id: \.id) { image in
                                NavigationLink {
                                    DetailRoot { ImageDetailView(model: model, imageID: image.id) }
                                } label: {
                                    ImageSummaryRow(image: image)
                                }
                            }
                        }
                    } else {
                        ContentUnavailableView("读取本地镜像", systemImage: "cube.box",
                                               description: Text("读取 NAS 上的镜像名称、标签与大小。"))
                        Button {
                            Task { await model.loadImages() }
                        } label: {
                            Label("读取镜像列表", systemImage: "arrow.down.circle")
                        }
                        .disabled(model.busy)
                        .accessibilityIdentifier("loadImages")
                    }
                } footer: {
                    Text("列表来自当前 NAS。查看详情可复制完整镜像 ID 和标签。")
                }
            }
        }
        .animation(.snappy, value: filteredImages)
        .animation(.snappy, value: model.imagePullTask)
        .animation(.snappy, value: model.busy)
        .navigationTitle("镜像")
        .searchable(text: $searchText, prompt: "搜索镜像、标签或 ID")
        .keyboardType(.asciiCapable)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                RefreshButton(title: "刷新镜像") { await model.loadImages() }
                .disabled(!model.connected || model.busy)
                .accessibilityIdentifier("refreshImages")
            }
        }
        .refreshable {
            guard model.connected, !model.busy else { return }
            await model.loadImages()
        }
    }
}

struct ImageDetailView: View {
    let model: ConnectionModel
    let imageID: String

    private var image: ManagedImage? {
        model.images?.first { $0.id == imageID }
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            ImagePullTaskSection(model: model)
            if !model.connected {
                ContentUnavailableView("连接已结束", systemImage: "network.slash",
                                       description: Text("重新连接 NAS 后查看最新镜像信息。"))
            } else if let image {
                Section {
                    ImageSummaryRow(image: image)
                }
                Section("镜像信息") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("镜像 ID").font(.caption).foregroundStyle(.secondary)
                        Text(image.id).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    LabeledContent("镜像大小", value: imageSize(image.sizeBytes))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("创建时间").font(.caption).foregroundStyle(.secondary)
                        Text(image.createdAt ?? "未知").font(.subheadline).textSelection(.enabled)
                    }
                }
                Section("仓库与标签") {
                    if image.repoTags.isEmpty {
                        Text("NAS 未返回镜像标签。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(image.repoTags.enumerated()), id: \.offset) { _, tag in
                            Label(tag, systemImage: "tag")
                                .font(.subheadline).textSelection(.enabled)
                        }
                    }
                }
            } else {
                ContentUnavailableView("镜像已不在当前列表", systemImage: "cube.transparent",
                                       description: Text("返回镜像列表并刷新，确认它是否已被移除或替换。"))
            }
        }
        .animation(.snappy, value: model.imagePullTask)
        .animation(.snappy, value: image == nil)
        .navigationTitle("镜像详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                RefreshButton(title: "刷新镜像") { await model.loadImages() }
                .disabled(!model.connected || model.busy)
            }
        }
    }
}

struct ImageMarketplaceView: View {
    let model: ConnectionModel
    @State private var keyword = ""
    @State private var submittedKeyword = ""
    @State private var result: ImageSearchPage?
    @State private var page = 1
    @State private var searching = false
    @State private var didSearch = false
    @State private var repository = ""
    @State private var tag = "latest"
    private let pageSize = 20

    private var canSearch: Bool {
        model.connected && model.activeVendor == .fnos && !model.busy && !searching
            && !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            OperationStatusView(model: model)
            ImagePullTaskSection(model: model)
            if !model.connected {
                ContentUnavailableView("尚未连接 NAS", systemImage: "network.slash",
                                       description: Text("连接设备后，即可访问 NAS 的镜像仓库。"))
            } else if model.activeVendor == .fnos {
                searchSection
                resultsSection
            } else {
                Section {
                    TextField("仓库，例如 library/nginx", text: $repository)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("imageRepository")
                    TextField("标签", text: $tag)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("imageTag")
                    if !repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Label("\(repository.trimmingCharacters(in: .whitespacesAndNewlines)):\(tag.trimmingCharacters(in: .whitespacesAndNewlines))",
                              systemImage: "shippingbox")
                            .font(.system(.subheadline, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    PullImageButton(model: model, repository: repository, tag: tag)
                } header: {
                    Text("手动指定镜像")
                } footer: {
                    Text("使用群晖 NAS 配置的默认镜像源。确认仓库名称和标签后，将由 NAS 下载镜像。")
                }
            }
        }
        .animation(.snappy, value: result)
        .animation(.snappy, value: searching)
        .animation(.snappy, value: model.imagePullTask)
        .navigationTitle("镜像市场")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.activeAddress) { _, _ in clearSearch() }
        .onChange(of: model.activeVendor) { _, _ in clearSearch() }
        .onChange(of: model.connected) { _, connected in
            if !connected { clearSearch() }
        }
    }

    private var searchSection: some View {
        Section {
            TextField("搜索仓库，例如 nginx", text: $keyword)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { if canSearch { Task { await search(page: 1, startNewSearch: true) } } }
                .accessibilityIdentifier("imageSearchKeyword")
            Button {
                Task { await search(page: 1, startNewSearch: true) }
            } label: {
                HStack {
                    Label("搜索镜像", systemImage: "magnifyingglass")
                    Spacer()
                    if searching { ProgressView() }
                }
            }
            .disabled(!canSearch)
            .accessibilityIdentifier("searchImages")
        } footer: {
            Text("搜索结果由当前飞牛 NAS 的镜像仓库返回。")
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if let result {
            Section {
                if result.repositories.isEmpty {
                    ContentUnavailableView("没有找到镜像", systemImage: "magnifyingglass",
                                           description: Text("仓库未返回匹配结果，请尝试其他关键词。"))
                } else {
                    ForEach(Array(result.repositories.enumerated()), id: \.offset) { _, repository in
                        NavigationLink {
                            ImageRepositoryDetailView(model: model, repository: repository)
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                IconBadge(symbol: "shippingbox.fill", color: .indigo)
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(repository.slug).font(.headline)
                                    if let description = repository.description, !description.isEmpty {
                                        Text(description)
                                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                    }
                                    HStack(spacing: 16) {
                                        Label(repository.stars.map { String($0) } ?? "未知", systemImage: "star")
                                        Label(repository.pulls ?? "未知", systemImage: "arrow.down.circle")
                                    }
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                HStack {
                    Button { Task { await search(page: page - 1) } } label: {
                        Label("上一页", systemImage: "chevron.left")
                    }
                    .disabled(page <= 1 || model.busy || searching)
                    Spacer()
                    Text("第 \(page) 页").font(.subheadline).foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(page)))
                    Spacer()
                    Button { Task { await search(page: page + 1) } } label: {
                        HStack(spacing: 4) {
                            Text("下一页")
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }
                    }
                    .disabled(page * pageSize >= result.total || result.repositories.isEmpty || model.busy || searching)
                }
                .buttonStyle(.borderless)
            } header: {
                Text("“\(submittedKeyword)” · 共 \(result.total) 个仓库")
            }
        } else if searching {
            Section {
                ProgressView("正在搜索镜像…").frame(maxWidth: .infinity)
            }
        } else {
            ContentUnavailableView(didSearch ? "搜索未完成" : "搜索镜像仓库",
                                   systemImage: didSearch ? "exclamationmark.magnifyingglass" : "cube.box",
                                   description: Text(didSearch ? "请查看上方提示后重试。" : "输入关键词，查看可用镜像及版本标签。"))
        }
    }

    private func search(page requestedPage: Int, startNewSearch: Bool = false) async {
        guard model.connected, model.activeVendor == .fnos, !model.busy, !searching else { return }
        let query = startNewSearch ? keyword.trimmingCharacters(in: .whitespacesAndNewlines) : submittedKeyword
        guard !query.isEmpty else { return }
        let address = model.activeAddress
        searching = true
        didSearch = true
        result = nil
        defer { searching = false }
        let fetched = await model.searchImages(keyword: query, page: requestedPage, pageSize: pageSize)
        guard model.connected, model.activeAddress == address, model.activeVendor == .fnos else { return }
        result = fetched
        if fetched != nil {
            submittedKeyword = query
            page = requestedPage
        }
    }

    private func clearSearch() {
        result = nil
        didSearch = false
        page = 1
        submittedKeyword = ""
    }
}

private struct ImageRepositoryDetailView: View {
    let model: ConnectionModel
    let repository: ImageSearchRepository
    @State private var tags: [String]?
    @State private var loading = false
    @State private var selectedTag: String?

    var body: some View {
        List {
            OperationStatusView(model: model)
            ImagePullTaskSection(model: model)
            if !model.connected || model.activeVendor != .fnos {
                ContentUnavailableView("连接已结束", systemImage: "network.slash",
                                       description: Text("重新连接飞牛 NAS 后查看镜像版本。"))
            } else {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        IconBadge(symbol: "shippingbox.fill", color: .indigo)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(repository.slug).font(.headline).textSelection(.enabled)
                            if let description = repository.description, !description.isEmpty {
                                Text(description).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    if loading {
                        ProgressView("正在读取版本标签…").frame(maxWidth: .infinity)
                    } else if let tags {
                        if tags.isEmpty {
                            ContentUnavailableView("暂无版本标签", systemImage: "tag",
                                                   description: Text("仓库未返回可用标签。"))
                        } else {
                            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                                Button {
                                    selectedTag = tag
                                } label: {
                                    HStack {
                                        Label(tag, systemImage: "tag").foregroundStyle(.primary)
                                        Spacer()
                                        if selectedTag == tag {
                                            Image(systemName: "checkmark").foregroundStyle(.teal)
                                                .transition(.scale.combined(with: .opacity))
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ContentUnavailableView("尚未读取版本标签", systemImage: "tag",
                                           description: Text("点按右上角刷新读取版本。"))
                    }
                } header: {
                    Text("版本标签")
                } footer: {
                    Text("标签由 NAS 的镜像仓库返回。选择版本后可提交下载。")
                }
                if let selectedTag {
                    Section("下载所选版本") {
                        Label("\(repository.slug):\(selectedTag)", systemImage: "shippingbox")
                            .font(.system(.subheadline, design: .monospaced))
                            .textSelection(.enabled)
                        PullImageButton(model: model, repository: repository.slug, tag: selectedTag)
                    }
                }
            }
        }
        .animation(.snappy, value: selectedTag)
        .animation(.snappy, value: tags)
        .animation(.snappy, value: loading)
        .animation(.snappy, value: model.imagePullTask)
        .sensoryFeedback(.selection, trigger: selectedTag)
        .navigationTitle("仓库详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                RefreshButton(title: "刷新版本") { await loadTags() }
                .disabled(!model.connected || model.activeVendor != .fnos || model.busy || loading)
            }
        }
        .task { await loadTags() }
        .onChange(of: model.connected) { _, connected in
            if !connected { tags = nil; selectedTag = nil }
        }
        .onChange(of: model.activeAddress) { _, _ in tags = nil; selectedTag = nil }
    }

    private func loadTags() async {
        guard model.connected, model.activeVendor == .fnos, !model.busy, !loading else { return }
        let address = model.activeAddress
        loading = true
        tags = nil
        selectedTag = nil
        defer { loading = false }
        let fetched = await model.imageTags(repository: repository.slug)
        guard model.connected, model.activeAddress == address, model.activeVendor == .fnos else { return }
        tags = fetched
    }
}

private struct PullImageButton: View {
    let model: ConnectionModel
    let repository: String
    let tag: String
    @State private var showingConfirmation = false
    @State private var confirmedRepository = ""
    @State private var confirmedTag = ""
    @State private var confirmedAddress: String?
    @State private var confirmedVendor: NASVendor?

    private var normalizedRepository: String { repository.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedTag: String { tag.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Button {
            confirmedRepository = normalizedRepository
            confirmedTag = normalizedTag
            confirmedAddress = model.activeAddress
            confirmedVendor = model.activeVendor
            showingConfirmation = true
        } label: {
            Label("拉取镜像", systemImage: "arrow.down.circle")
        }
        .disabled(!model.connected || model.busy || model.isImagePullPending || normalizedRepository.isEmpty || normalizedTag.isEmpty)
        .accessibilityIdentifier("pullImage")
        .confirmationDialog("确认拉取镜像", isPresented: $showingConfirmation, titleVisibility: .visible) {
            Button("下载到 NAS") {
                guard model.connected, model.activeAddress == confirmedAddress,
                      model.activeVendor == confirmedVendor else { return }
                Task { await model.pullImage(repository: confirmedRepository, tag: confirmedTag) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将镜像 \(confirmedRepository):\(confirmedTag) 下载到 \(confirmedVendor?.rawValue ?? "NAS")（\(confirmedAddress ?? "当前设备")）。下载会使用 NAS 的网络和存储空间。")
        }
    }
}

private struct ImagePullTaskSection: View {
    let model: ConnectionModel

    var body: some View {
        if model.connected, let task = model.imagePullTask {
            Section("镜像下载任务") {
                Label(task.reference, systemImage: "shippingbox")
                    .font(.system(.subheadline, design: .monospaced))
                    .textSelection(.enabled)
                switch task.state {
                case .queued:
                    Label("NAS 已接受任务", systemImage: "clock")
                case .downloading:
                    HStack {
                        Label("正在下载", systemImage: "arrow.down.circle")
                            .symbolEffect(.pulse)
                        Spacer()
                        ProgressView()
                    }
                case .installed:
                    Label("本地镜像已确认", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .failed:
                    Label("下载失败", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                case .unknown:
                    Label("完成状态未确认", systemImage: "questionmark.circle")
                    Text("请刷新状态或检查 NAS，确认结果后再决定是否重试。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message = task.message, !message.isEmpty {
                    Text(message).font(.subheadline).foregroundStyle(.secondary)
                }
                if model.isPollingImagePull {
                    Text("正在自动检查任务状态。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if task.state.canPoll {
                    Text("自动检查已结束，可手动刷新状态。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !task.state.isTerminal {
                    Button {
                        Task { await model.refreshImagePullTask() }
                    } label: {
                        Label("刷新任务状态", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("refreshImagePullTask")
                }
            }
            .sensoryFeedback(trigger: task.state) { _, state in
                switch state {
                case .installed: .success
                case .failed: .error
                default: nil
                }
            }
        }
    }
}

private struct ImageSummaryRow: View {
    let image: ManagedImage

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(symbol: "cube.box.fill")
            VStack(alignment: .leading, spacing: 7) {
                Text(image.repoTags.first ?? "无标签镜像")
                    .font(.headline).lineLimit(2)
                if image.repoTags.count > 1 {
                    Text("另有 \(image.repoTags.count - 1) 个标签")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(imageSize(image.sizeBytes))
                    .font(.caption).foregroundStyle(.secondary)
                Text(image.id).font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 6)
    }
}

private func imageSize(_ bytes: Int64?) -> String {
    guard let bytes, bytes >= 0 else { return "大小未知" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
