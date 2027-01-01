import SwiftUI

enum StatusDisplay: String, CaseIterable {
    case icon = "仅图标"
    case mode = "路由模式"
    case model = "默认模型"

    @MainActor func title(_ model: DesktopModel) -> String {
        if self == .icon { return "" }
        if model.phase != .running { return " " + model.phase.rawValue }
        if case let .fixed(ref) = model.settings.route(for: .desktop) {
            if self == .mode { return " 固定" }
            return " " + (ref.model.count <= 18 ? ref.model : String(ref.model.prefix(17)) + "…")
        }
        return " 智能"
    }
}

struct StatusView: View {
    @ObservedObject var model: DesktopModel
    @Binding var display: StatusDisplay
    var open: (Page) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 35, height: 35)
                VStack(alignment: .leading, spacing: 3) {
                    Text("vSR Desktop").font(.headline)
                    StatusLabel(phase: model.phase)
                }
                Spacer()
                if !model.settings.models.isEmpty { GatewayButton(model: model) }
            }
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
                    .lineLimit(3).help(problem)
            }
            Divider()
            if model.settings.models.isEmpty {
                Text("添加并启用服务商后，即可在这里切换模型。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Client.allCases, id: \.self) { client in
                    HStack(spacing: 12) {
                        Text(client.title).frame(width: 90, alignment: .leading)
                        RouteMenu(model: model, client: client) { open(.decision) }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            Divider()
            HStack {
                Button("服务商") { open(.providers) }
                Button("智能路由") { open(.decision) }
                Button("客户端") { open(.clients) }
                Spacer()
                Menu {
                    Picker("状态栏显示", selection: $display) {
                        ForEach(StatusDisplay.allCases, id: \.self) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Button("复制网关地址") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.gateway, forType: .string)
                    }
                    Button("打开数据目录") { NSWorkspace.shared.open(model.storage.directory) }
                    Divider()
                    Button("退出 vSR Desktop") { DesktopApp.requestQuit() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).fixedSize().help("状态栏显示与更多操作")
                .accessibilityLabel("更多操作")
            }
            HStack(spacing: 12) {
                Button("打开主窗口") { open(.overview) }
                Spacer(minLength: 0)
                Button("Dashboard") { open(.dashboard) }.disabled(!model.running)
                Button("Playground") { open(.playground) }.disabled(!model.running)
            }
            .buttonStyle(.link)
            .font(.callout)
        }
        .padding(16).frame(width: 354)
    }
}
