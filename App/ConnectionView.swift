import SwiftUI
import QCCore

struct ConnectionView: View {
    @State private var model = ConnectionModel()
    @State private var selection = AppTab.devices
    @State private var composeDraft = ""
    @State private var showsComposeDraft = false

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { DeviceHomeView(model: model) { showsComposeDraft = true } }
                .id(model.connectionID)
                .tabItem { Label("设备", systemImage: "externaldrive.connected.to.line.below") }
                .tag(AppTab.devices)
            NavigationStack { ContainerListView(model: model) }
                .id(model.connectionID)
                .tabItem { Label("容器", systemImage: "shippingbox") }
                .tag(AppTab.containers)
            NavigationStack { ProjectListView(model: model) { showsComposeDraft = true } }
                .id(model.connectionID)
                .tabItem { Label("项目", systemImage: "square.stack.3d.up") }
                .tag(AppTab.projects)
            NavigationStack { ImageHomeView(model: model) }
                .id(model.connectionID)
                .tabItem { Label("镜像", systemImage: "cube.box") }
                .tag(AppTab.images)
            NavigationStack { AppSettingsView(model: model) }
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .tint(.teal)
        .sheet(isPresented: $showsComposeDraft) {
            ComposeDraftView(model: model, draft: $composeDraft)
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { selection = .devices }
        }
        .sensoryFeedback(.selection, trigger: selection)
        .sensoryFeedback(trigger: model.connected) { _, connected in connected ? .success : nil }
    }
}

// MARK: - Shared look and motion

extension View {
    func card(radius: CGFloat = 20, padding: CGFloat = 20) -> some View {
        self.padding(padding)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// Fade and rise into place, staggered by `index`.
    func appear(_ index: Int) -> some View { modifier(Appear(index: index)) }
}

private struct Appear: ViewModifier {
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 18)
            .onAppear {
                withAnimation(.spring(duration: 0.5).delay(Double(index) * 0.07)) { shown = true }
            }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

struct IconBadge: View {
    let symbol: String
    var color = Color.teal

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 38, height: 38)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct RefreshButton: View {
    let title: String
    let action: @MainActor () async -> Void
    @State private var spins = 0

    var body: some View {
        Button {
            spins += 1
            Task { await action() }
        } label: {
            Label(title, systemImage: "arrow.clockwise").symbolEffect(.rotate, value: spins)
        }
    }
}

private enum AppTab { case devices, containers, projects, images, settings }

struct OperationStatusView: View {
    let model: ConnectionModel

    var body: some View {
        if model.busy || model.message != nil {
            VStack(alignment: .leading, spacing: 10) {
                if model.busy { ProgressView("正在请求 NAS…") }
                if let message = model.message {
                    Label("操作结果", systemImage: "info.circle").font(.caption.weight(.medium))
                    Text(message)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("operationResult")
                }
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

extension ContainerAction {
    var displayName: String {
        switch self {
        case .start: "启动"
        case .stop: "停止"
        case .restart: "重启"
        }
    }
}
