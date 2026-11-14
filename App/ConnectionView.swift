import SwiftUI
import QCCore

struct ConnectionView: View {
    @State private var model = ConnectionModel()
    @State private var selection = AppTab.devices
    @State private var composeDraft = ""
    @State private var savedComposeDraftID: UUID?
    @State private var showsComposeDraft = false
    @State private var roomForColumns = false
    @Environment(\.horizontalSizeClass) private var widthClass

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { DeviceHomeView(model: model) { showsComposeDraft = true } }
                .id(model.connectionID)
                .tabItem { Label("设备", systemImage: "externaldrive.connected.to.line.below") }
                .tag(AppTab.devices)
            split("选择一个容器", "shippingbox") { ContainerListView(model: model) }
                .tabItem { Label("容器", systemImage: "shippingbox") }
                .tag(AppTab.containers)
            projectsTab
                .tabItem { Label("项目", systemImage: "square.stack.3d.up") }
                .tag(AppTab.projects)
            split("选择一个镜像", "cube.box") { ImageHomeView(model: model) }
                .tabItem { Label("镜像", systemImage: "cube.box") }
                .tag(AppTab.images)
            NavigationStack { AppSettingsView(model: model) }
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .sheet(isPresented: $showsComposeDraft) {
            ComposeDraftView(model: model, draft: $composeDraft, savedDraftID: $savedComposeDraftID)
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { selection = .devices }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 800 } action: { roomForColumns = $0 }
        .sensoryFeedback(.selection, trigger: selection)
        .tint(.teal) // after .sheet so presented sheets inherit it
        .sensoryFeedback(trigger: model.connected) { _, connected in connected ? .success : nil }
    }

    private var projectsTab: some View {
        Group {
            if roomForColumns && widthClass == .regular {
                split("选择一个项目", "square.stack.3d.up") { projects }
            } else {
                NavigationStack { projects }
            }
        }
        .id(model.connectionID)
    }

    private var projects: some View {
        ProjectListView(model: model) { showsComposeDraft = true }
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
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 38

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(color)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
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

extension ConnectionView {
    /// List beside its detail on the Duo inner screen; collapses to a plain stack on the outer screen.
    private func split(_ placeholder: String, _ symbol: String,
                       @ViewBuilder sidebar: () -> some View) -> some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar().listStyle(.insetGrouped).toolbar(removing: .sidebarToggle)
        } detail: {
            ContentUnavailableView(placeholder, systemImage: symbol)
        }
        .navigationSplitViewStyle(.balanced)
        // The inner screen in portrait is regular width but too narrow to tile two columns
        // (the system overlays the list on a dimmed detail), so collapse to a stack there.
        .environment(\.horizontalSizeClass, roomForColumns ? widthClass : .compact)
        .environment(\.splitActive, roomForColumns && widthClass == .regular)
        .id(model.connectionID)
    }
}

extension EnvironmentValues {
    @Entry var splitActive = false
    /// Set in a split-view detail column: the list beside it already shows the status.
    @Entry var hidesOperationStatus = false
}

/// Root of a page opened from a split-view list. Beside the list it needs its own stack,
/// otherwise pages pushed from it replace it and there is no Back button.
struct DetailRoot<Content: View>: View {
    @Environment(\.splitActive) private var splitActive
    @ViewBuilder var content: Content

    var body: some View {
        if splitActive {
            NavigationStack { content }.environment(\.hidesOperationStatus, true)
        } else {
            content
        }
    }
}

private enum AppTab { case devices, containers, projects, images, settings }

struct OperationStatusView: View {
    let model: ConnectionModel
    @Environment(\.hidesOperationStatus) private var hidden

    var body: some View {
        if !hidden, model.busy || model.message != nil {
            VStack(alignment: .leading, spacing: 10) {
                if model.busy { ProgressView("正在请求 NAS…") }
                if let message = model.message {
                    HStack {
                        Label("操作结果", systemImage: "info.circle").font(.caption.weight(.medium))
                        Spacer()
                        if !model.busy {
                            Button("关闭", systemImage: "xmark.circle.fill") {
                                withAnimation(.snappy) { model.dismissMessage() }
                            }
                            .labelStyle(.iconOnly).font(.body)
                            .foregroundStyle(.tertiary)
                            .buttonStyle(.borderless)
                        }
                    }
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
