import SwiftUI

typealias UIState<Value> = SwiftUI.State<Value>

enum Page: String, CaseIterable {
    case overview = "概览"
    case providers = "服务商"
    case decision = "智能路由"
    case clients = "客户端"
    case dashboard = "Dashboard"
    case playground = "Playground"
    case requests = "请求记录"

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .providers: "server.rack"
        case .decision: "arrow.triangle.branch"
        case .clients: "terminal"
        case .dashboard: "rectangle.3.group"
        case .playground: "bubble.left.and.bubble.right"
        case .requests: "clock.arrow.circlepath"
        }
    }

    var path: String? {
        switch self {
        case .dashboard: "/"
        case .playground: "/playground"
        case .requests: "/observe/requests"
        default: nil
        }
    }
}

extension Client {
    var title: String {
        switch self {
        case .desktop: "默认模型"
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .pi: "Pi"
        }
    }

    var symbol: String {
        switch self {
        case .desktop: "square.stack.3d.up"
        case .codex: "terminal"
        case .claude: "chevron.left.forwardslash.chevron.right"
        case .pi: "function"
        }
    }
}

extension DesktopSettings {
    func title(for client: Client) -> String {
        switch route(for: client) {
        case .fixed(let ref): label(for: ref)
        case .automatic: "智能路由"
        case nil: "未选择模型"
        }
    }
}

@MainActor
final class Navigation: ObservableObject {
    struct Edit: Identifiable {
        let id = UUID()
        var provider: Provider?
        var storedKey: String?
    }
    @Published var page = Page.overview {
        willSet { if page.path == nil { previous = page } }
    }
    @Published var edit: Edit?
    var previous = Page.overview

    func open(_ target: Page) {
        page = target
    }
}

struct DesktopView: View {
    @ObservedObject var model: DesktopModel
    @ObservedObject var navigation: Navigation
    @UIState private var webRevision = 0

    var body: some View {
        HStack(spacing: 0) {
            if let path = navigation.page.path, model.running {
                web(path)
            } else {
                sidebar
                Divider()
                VStack(spacing: 0) {
                    if let problem = model.problem { warning(problem) }
                    ScrollView {
                        Group {
                            switch navigation.page {
                            case .overview: Overview(model: model, navigation: navigation)
                            case .providers: ProvidersView(model: model, navigation: navigation)
                            case .decision: DecisionView(model: model, navigation: navigation)
                            case .clients: ClientsView(model: model)
                            default: offline
                            }
                        }
                        .frame(maxWidth: 860, alignment: .leading)
                        .padding(32)
                        .frame(maxWidth: .infinity)
                    }
                    .id(navigation.page)
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 870, minHeight: 600)
        .tint(.indigo)
        .sheet(item: $navigation.edit) { edit in
            ProviderEditor(provider: edit.provider, storedKey: edit.storedKey) { provider, key in
                try await model.saveProvider(provider, key: key)
                if model.settings.providers.count == 1 && edit.provider == nil { navigation.open(.overview) }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 34, height: 34)
                Text("vSR Desktop").font(.title3.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.top, 15)
            List(selection: $navigation.page) {
                Section("路由") {
                    ForEach(Page.allCases.filter { $0.path == nil }, id: \.self) { item in
                        navRow(item)
                    }
                }
                Section("Web 控制台") {
                    ForEach(Page.allCases.filter { $0.path != nil }, id: \.self) { item in
                        navRow(item)
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    StatusLabel(phase: model.phase)
                    Text(verbatim: "127.0.0.1:\(model.ports.gateway)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await model.toggleGateway() }
                } label: {
                    Image(systemName: "power")
                        .font(.headline).frame(width: 24, height: 24)
                }
                .disabled(model.phase.busy || model.settings.models.isEmpty)
                .help(model.running ? "停止网关" : "启动网关")
                .accessibilityLabel(model.running ? "停止网关" : "启动网关")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 17)
        }
        .frame(width: 196)
        .background(.regularMaterial)
    }

    private func navRow(_ page: Page) -> some View {
        Label(page.rawValue, systemImage: page.symbol)
            .padding(.vertical, 4)
            .tag(page)
    }

    private func warning(_ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("查看日志") { NSWorkspace.shared.open(model.storage.directory) }
            Button { model.problem = nil } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding()
        .background(.orange.opacity(0.09))
    }

    private var offline: some View {
        ContentUnavailableView {
            Label(navigation.page.rawValue, systemImage: navigation.page.symbol)
        } description: {
            Text("启动本地网关后即可打开 Web 控制台。")
        } actions: {
            if model.settings.models.isEmpty {
                Button("配置服务商") { navigation.open(.providers) }
            } else {
                GatewayButton(model: model)
            }
        }
        .frame(minHeight: 400)
    }

    private func web(_ path: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    navigation.open(navigation.previous)
                } label: {
                    Label("返回桌面", systemImage: "chevron.left")
                }
                Spacer()
                Picker("Web 控制台", selection: $navigation.page) {
                    ForEach(Page.allCases.filter { $0.path != nil }, id: \.self) { page in
                        Text(page.rawValue).tag(page)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 360)
                Spacer()
                Button { webRevision += 1 } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
                .help("重新登录并加载控制台")
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 16)
            Divider()
            DashboardView(port: model.ports.dashboard, adminPassword: model.adminPassword, path: path,
                          ownsPort: model.runtime.ownsDashboardPort)
                .id("\(path)-\(webRevision)")
        }
    }
}

struct StatusLabel: View {
    let phase: GatewayPhase

    var body: some View {
        HStack(spacing: 6) {
            if phase.busy {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(phase == .running ? Color.green : (phase == .failed ? .orange : .secondary))
                    .frame(width: 8, height: 8)
            }
            Text(phase.rawValue).font(.callout.weight(.medium))
        }
    }
}

struct GatewayButton: View {
    @ObservedObject var model: DesktopModel
    var body: some View {
        Button {
            Task { await model.toggleGateway() }
        } label: {
            Label(model.running ? "停止网关" : "启动网关", systemImage: model.running ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(model.running ? Color.secondary : .indigo)
        .controlSize(.large)
        .disabled(model.phase.busy || model.settings.models.isEmpty)
    }
}

struct PageTitle: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 25, weight: .bold))
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 15) { content }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.09)))
    }
}

struct CopyButton: View {
    let value: String
    @UIState private var copied = false

    var body: some View {
        Button {
            let board = NSPasteboard.general
            board.clearContents()
            copied = board.setString(value, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(copied ? "已复制" : "复制")
        .help(copied ? "已复制" : "复制")
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
    }
}
