import SwiftUI
import QCCore

struct DeviceHomeView: View {
    @Bindable var model: ConnectionModel
    let editCompose: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var showingLogin = false
    @State private var showingHistory = false
    @State private var roomForTwo = false // Duo inner screen, or any landscape with room for two columns
    /// Large accessibility text needs the full width for each card.
    private var wide: Bool { roomForTwo && !textSize.isAccessibilitySize }
    @State private var drift = false

    private let cardColumns = [GridItem(.adaptive(minimum: 280), spacing: 12)]

    private var runningCount: Int {
        model.containers.filter { $0.state.lowercased() == "running" }.count
    }

    private var stoppedCount: Int {
        model.containers.filter { ["stopped", "exited"].contains($0.state.lowercased()) }.count
    }

    private var attentionContainers: [ManagedContainer] {
        model.containers.filter { ContainerStatusFilter.attention.includes($0.state) }
    }

    var body: some View {
        // Side by side when unfolded; the layout swap animates with the fold.
        let top = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                       : AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                top {
                    hero.appear(0)
                    Group {
                        if model.connected { connectedDevice } else { connectPrompt }
                    }
                    .appear(1)
                }
                .fixedSize(horizontal: false, vertical: true)
                OperationStatusView(model: model)
                if model.connected {
                    containerSummary.appear(2)
                    if !attentionContainers.isEmpty { attentionSection.appear(3) }
                    destinations.appear(3)
                    if !model.containers.isEmpty { containerShortcuts.appear(4) }
                }
            }
            .padding(20)
            .animation(.snappy, value: model.busy)
            .animation(.snappy, value: model.containers)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 520 } action: { isWide in
            withAnimation(.smooth) { roomForTwo = isWide }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("设备")
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showingHistory = true } label: {
                        Label("历史连接", systemImage: "clock.arrow.circlepath")
                    }
                    .accessibilityIdentifier("connectionHistory")
                }
            }
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) {
                    RefreshButton(title: "刷新设备") { await model.refresh() }
                }
            }
        }
        .disabled(model.busy)
        .refreshable {
            if model.connected { await model.refresh() }
        }
        .sheet(isPresented: $showingLogin) {
            NASLoginView(model: model)
        }
        .sheet(isPresented: $showingHistory) {
            SavedConnectionsView(model: model)
        }
    }

    private var hero: some View {
        let short = heightClass == .compact
        return VStack(alignment: .leading, spacing: short ? 10 : 18) {
            HStack {
                Label("QCDOCKER", systemImage: "shippingbox.fill")
                    .font(.caption.weight(.bold))
                    .tracking(2)
                Spacer()
                Image(systemName: "server.rack")
                    .font(.system(size: short ? 22 : 32, weight: .light))
                    .symbolEffect(.pulse, isActive: model.busy)
                    .accessibilityHidden(true)
            }
            Text(model.connected ? "你的 NAS，尽在掌握。" : "连接 NAS，\n随时掌握容器。")
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
            if !short {
                Text(model.connected ? "查看当前状态，管理正在运行的服务。" : "为群晖与飞牛打造的原生容器管理工具。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .foregroundStyle(.white)
        .padding(short ? 16 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.24, blue: 0.29), Color(red: 0.08, green: 0.42, blue: 0.43)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(Color.mint.opacity(0.45)).frame(width: 220).blur(radius: 60)
                    .offset(x: drift ? 130 : -30, y: drift ? -50 : 70)
                Circle().fill(Color.cyan.opacity(0.3)).frame(width: 170).blur(radius: 50)
                    .offset(x: drift ? -110 : 90, y: drift ? 60 : -40)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 7).repeatForever(autoreverses: true)) { drift = true }
        }
    }

    private var connectPrompt: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.hasSavedCredentials { savedLogin }
            Button {
                showingLogin = true
            } label: {
                Label(model.address.isEmpty && model.fnID.isEmpty && model.quickConnectID.isEmpty ? "添加 NAS" : "连接 NAS",
                      systemImage: "plus.circle.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 16))
            .tint(.teal)
            Text("可用 IP 或域名连接 NAS，也可填写群晖 QuickConnect ID 或飞牛 FN ID。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .animation(.snappy, value: model.hasSavedCredentials)
    }

    private var vendorTitle: some View {
        HStack(spacing: 12) {
            IconBadge(symbol: "externaldrive.connected.to.line.below.fill")
            Text(model.activeVendor?.rawValue ?? "NAS").font(.title3.bold())
        }
    }

    private var connectedPill: some View {
        Label("已连接", systemImage: "checkmark.circle.fill")
            .font(.caption.weight(.medium)).foregroundStyle(.green)
            .fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.green.opacity(0.12), in: Capsule())
    }

    private var connectedDevice: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    vendorTitle
                    Spacer(minLength: 8)
                    connectedPill
                }
                VStack(alignment: .leading, spacing: 8) {
                    vendorTitle
                    connectedPill
                }
            }
            Text(model.activeAddress ?? "")
                .font(.subheadline).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let updated = model.containersUpdatedAt {
                Label("容器状态读取于 \(updated.formatted(date: .omitted, time: .shortened))", systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card()
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("需要关注 · \(attentionContainers.count)", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
                .symbolEffect(.bounce, value: attentionContainers.count)
            LazyVGrid(columns: cardColumns, spacing: 10) {
                ForEach(attentionContainers.prefix(3), content: containerLink)
            }
            if attentionContainers.count > 3 {
                Text("另有 \(attentionContainers.count - 3) 个异常状态，请到容器页查看。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var containerShortcuts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("容器速览").font(.headline)
            LazyVGrid(columns: cardColumns, spacing: 10) {
                ForEach(model.containers.prefix(wide ? 4 : 3), content: containerLink)
            }
        }
    }

    private func containerLink(_ container: ManagedContainer) -> some View {
        NavigationLink {
            ContainerDetailView(model: model, containerID: container.id)
        } label: {
            HStack(spacing: 12) {
                IconBadge(symbol: "shippingbox.fill", color: container.stateColor)
                VStack(alignment: .leading, spacing: 5) {
                    Text(container.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    ContainerStateLabel(state: container.state)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card(radius: 16, padding: 14)
        }
        .buttonStyle(PressableStyle())
    }

    private var containerSummary: some View {
        let columnCount = textSize.isAccessibilitySize ? 1 : (wide ? 4 : 2)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: columnCount)
        return VStack(alignment: .leading, spacing: 12) {
            Text("容器概览").font(.headline)
            LazyVGrid(columns: columns, spacing: 10) {
                countTile("总数", count: model.containers.count, symbol: "shippingbox.fill", color: .teal)
                countTile("运行中", count: runningCount, symbol: "play.fill", color: .green)
                countTile("已停止", count: stoppedCount, symbol: "stop.fill", color: .gray)
                countTile("其他", count: model.containers.count - runningCount - stoppedCount,
                          symbol: "exclamationmark.triangle.fill", color: .orange)
            }
        }
    }

    private func countTile(_ label: String, count: Int, symbol: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: symbol).font(.caption).foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            Text(count, format: .number)
                .font(.system(.title, design: .rounded, weight: .bold)).monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 16, padding: 16)
        .animation(.snappy, value: count)
        .accessibilityElement(children: .combine)
    }

    private var destinations: some View {
        LazyVGrid(columns: cardColumns, spacing: 12) {
            NavigationLink {
                ContainerListView(model: model)
            } label: {
                destinationLabel("容器", subtitle: "状态、详情与服务操作", icon: "shippingbox.fill")
            }
            NavigationLink {
                ProjectListView(model: model, editCompose: editCompose)
            } label: {
                destinationLabel("Compose 项目", subtitle: "查看项目与容器数量", icon: "square.stack.3d.up.fill")
            }
        }
        .buttonStyle(PressableStyle())
    }

    private func destinationLabel(_ title: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 14) {
            IconBadge(symbol: icon)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .card(padding: 18)
    }

    private var savedLogin: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconBadge(symbol: "key.fill")
                VStack(alignment: .leading, spacing: 2) {
                    Text("已保存登录").font(.headline)
                    if let latest = model.savedConnections.first {
                        Text("\(latest.vendor.rawValue) · \(latest.destination)")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                Text(model.savedConnections.count, format: .number)
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(Color.teal.opacity(0.12), in: Capsule())
                    .contentTransition(.numericText(value: Double(model.savedConnections.count)))
                    .accessibilityLabel("\(model.savedConnections.count) 条记录")
            }
            Button { showingHistory = true } label: {
                Label("历史连接", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 12)).tint(.teal)
            .accessibilityIdentifier("connectionHistory")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

private struct SavedConnectionsView: View {
    let model: ConnectionModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingLogin = false
    @State private var switching: SavedConnection.ID?

    var body: some View {
        NavigationStack {
            List {
                if model.savedConnections.isEmpty {
                    ContentUnavailableView("暂无历史连接", systemImage: "clock", description: Text("登录时启用记住账号密码，即可在此切换。"))
                        .listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(model.savedConnections, content: row)
                    } footer: {
                        Text("轻点切换连接；长按或左滑可检查登录信息、输入验证码或移除记录。")
                    }
                }
                Section {
                    Button {
                        model.prepareNewConnection()
                        showingLogin = true
                    } label: {
                        Label("添加 NAS 连接", systemImage: "plus.circle.fill")
                    }
                    .disabled(model.busy)
                    OperationStatusView(model: model)
                }
            }
            .animation(.snappy, value: model.savedConnections)
            .animation(.snappy, value: model.busy)
            .navigationTitle("历史连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Label("完成", systemImage: "checkmark") }.disabled(model.busy)
                }
            }
        }
        .interactiveDismissDisabled(model.busy)
        .sheet(isPresented: $showingLogin) { NASLoginView(model: model) }
    }

    private func row(_ connection: SavedConnection) -> some View {
        let active = model.activeSavedConnectionID == connection.id
        return Button {
            let previous = model.connectionID
            switching = connection.id
            Task {
                await model.switchToSavedConnection(connection.id)
                switching = nil
                if model.connectionID != previous { dismiss() }
            }
        } label: {
            HStack(spacing: 12) {
                IconBadge(symbol: connection.mode == .direct ? "network" : "point.3.connected.trianglepath.dotted",
                          color: active ? .green : .teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text(connection.destination)
                        .font(.body.weight(.medium)).foregroundStyle(Color.primary)
                        .lineLimit(2).truncationMode(.middle)
                    HStack(spacing: 4) {
                        Image(systemName: "person.fill").imageScale(.small)
                        Text("\(connection.vendor.rawValue) · \(connection.username)")
                    }
                    .font(.subheadline).foregroundStyle(Color.secondary)
                }
                Spacer(minLength: 8)
                if switching == connection.id {
                    ProgressView()
                } else if active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3).foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel("当前连接")
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .disabled(model.busy || active)
        .contextMenu {
            Button("检查登录信息或输入验证码", systemImage: "person.badge.key") {
                showingLogin = model.prepareSavedConnection(connection.id)
            }
            Button("移除此记录", systemImage: "trash", role: .destructive) {
                model.removeSavedConnection(connection.id)
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            Button("移除此记录", systemImage: "trash", role: .destructive) {
                model.removeSavedConnection(connection.id)
            }
            Button("检查登录信息或输入验证码", systemImage: "person.badge.key") {
                showingLogin = model.prepareSavedConnection(connection.id)
            }
            .tint(.teal)
        }
    }
}

struct NASLoginView: View {
    @Bindable var model: ConnectionModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case address, fnID, quickConnectID, username, password, otp }

    private var destination: String {
        switch model.connectionMode {
        case .direct: model.address
        case .fnConnect: model.fnID
        case .quickConnect: model.quickConnectID
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设备类型") {
                    Picker("NAS 平台", selection: $model.vendor) {
                        ForEach(NASVendor.allCases, id: \.self) { vendor in
                            Text(vendor.rawValue).tag(vendor)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("连接方式") {
                    Picker("连接方式", selection: $model.connectionMode) {
                        Text("IP / 域名").tag(NASConnectionMode.direct)
                        if model.vendor == .fnos {
                            Text("FN Connect").tag(NASConnectionMode.fnConnect)
                        } else {
                            Text("QuickConnect").tag(NASConnectionMode.quickConnect)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("nasConnectionMode")
                }

                switch model.connectionMode {
                case .direct: directAddress
                case .fnConnect: fnConnectID
                case .quickConnect: quickConnectID
                }
                accountLogin
            }
            .disabled(model.busy)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("连接 NAS")
            .navigationBarTitleDisplayMode(.inline)
            .animation(.snappy, value: model.connectionMode)
            .animation(.snappy, value: model.allowHTTP)
            .animation(.snappy, value: model.busy)
            .onChange(of: model.connectionMode) { _, _ in focusedField = nil }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("取消", systemImage: "xmark") }.disabled(model.busy)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil }
                }
            }
        }
        .interactiveDismissDisabled(model.busy)
    }

    private var directAddress: some View {
        Section {
            TextField(model.vendor == .synology ? "https://nas.example.com:5001" : "https://nas.example.com:5667",
                      text: $model.address)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focusedField, equals: .address)
                .accessibilityLabel("NAS 地址")
        } header: {
            Text("设备地址")
        } footer: {
            Text("填写带 http:// 或 https:// 的 NAS 管理地址，支持 IP 或 DDNS 域名。")
        }
    }

    private var fnConnectID: some View {
        Section {
            TextField("FN ID", text: $model.fnID)
                .keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focusedField, equals: .fnID)
                .accessibilityLabel("飞牛 FN ID")
                .accessibilityIdentifier("nasFNID")
        } header: {
            Text("飞牛 FN ID")
        } footer: {
            Text("填写在飞牛 NAS 上启用 FN Connect 时设置的 ID。下方填写该 NAS 的登录账号。")
        }
    }

    private var quickConnectID: some View {
        Section {
            TextField("QuickConnect ID", text: $model.quickConnectID)
                .keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focusedField, equals: .quickConnectID)
                .accessibilityLabel("群晖 QuickConnect ID")
                .accessibilityIdentifier("nasQuickConnectID")
        } header: {
            Text("群晖 QuickConnect ID")
        } footer: {
            Text("请先在群晖的 QuickConnect 设置中允许访问 DSM。App 会查找可用的 HTTPS 连接。")
        }
    }

    @ViewBuilder
    private var accountLogin: some View {
        Section("账号") {
            Label {
                TextField("用户名", text: $model.username)
                    .textContentType(.username).keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focusedField, equals: .username)
                    .accessibilityIdentifier("nasUsername")
            } icon: { fieldIcon("person.fill") }
            Label {
                SecureField("密码", text: $model.password)
                    .textContentType(.password).keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focusedField, equals: .password)
            } icon: { fieldIcon("lock.fill") }
            Label {
                TextField("两步验证码（如需要）", text: $model.otp)
                    .textContentType(.oneTimeCode).keyboardType(.numberPad)
                    .focused($focusedField, equals: .otp)
            } icon: { fieldIcon("number") }
        }

        Section {
            Toggle("记住账号密码", isOn: Binding(
                get: { model.rememberCredentialsForLogin },
                set: { model.setRememberCredentialsForLogin($0) }
            ))
            if model.connectionMode == .direct {
                Toggle("允许 HTTP 连接", isOn: $model.allowHTTP)
                if model.allowHTTP {
                    Label("HTTP 不加密连接，仅用于你确认可信的测试网络。", systemImage: "exclamationmark.shield")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        } footer: {
            Text("登录信息只保存在本机钥匙串，不通过 iCloud 同步。不保存验证码，也不会自动连接。")
        }

        Section {
            Button {
                focusedField = nil
                let previous = model.connectionID
                Task {
                    await model.connect()
                    if model.connected && model.connectionID != previous { dismiss() }
                }
            } label: {
                HStack(spacing: 8) {
                    if model.busy { ProgressView().tint(.white) }
                    Text(model.busy ? "正在连接…" : "连接 NAS").font(.headline)
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 16))
            .tint(.teal)
            .disabled(destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || model.username.isEmpty || model.password.isEmpty)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        OperationStatusView(model: model)
    }

    private func fieldIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).foregroundStyle(.teal).accessibilityHidden(true)
    }
}
