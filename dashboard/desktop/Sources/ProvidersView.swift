import SwiftUI

struct ProvidersView: View {
    @ObservedObject var model: DesktopModel
    @ObservedObject var navigation: Navigation
    @UIState private var removing: Provider?

    var body: some View {
        Group {
            if model.settings.providers.isEmpty {
                ContentUnavailableView {
                    Label("还没有服务商", systemImage: "server.rack")
                } description: {
                    Text("添加时可填入预设，或手动输入 API 基础地址。")
                } actions: {
                    addButton
                }
            } else {
                providers
            }
        }
        .disabled(model.phase.busy)
        .confirmationDialog("移除服务商", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { provider in
            Button("移除", role: .destructive) {
                model.perform { try await model.removeProvider(provider) }
            }
            Button("取消", role: .cancel) {}
        } message: { provider in
            Text("将从本机移除“\(provider.name)”及其保存的密钥。移除最后一个可用服务商会停止网关。")
        }
    }

    private var addButton: some View {
        Button { navigation.edit = .init() } label: {
            Label("添加服务商", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                PageTitle(title: "服务商", detail: "添加本地或云端 API，选择可用于路由的模型。")
                addButton
            }
            ForEach(model.settings.providers) { provider in
                Panel {
                    HStack {
                        Image(systemName: "server.rack").font(.title2).foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: provider.name).font(.headline).lineLimit(1).help(provider.name)
                            Text(protocolName(provider.api)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Toggle("启用", isOn: Binding(get: { provider.enabled }, set: { enabled in
                            model.perform { try await model.setEnabled(provider, enabled: enabled) }
                        }))
                        .toggleStyle(.switch).controlSize(.small).fixedSize()
                        Button("编辑") { edit(provider) }.fixedSize()
                        Button(role: .destructive) { removing = provider } label: {
                            Image(systemName: "trash")
                        }
                        .help("移除服务商").accessibilityLabel("移除服务商")
                    }
                    HStack {
                        Text(verbatim: provider.baseURL)
                            .font(.callout.monospaced()).textSelection(.enabled).lineLimit(2)
                        Spacer()
                        Label(provider.requiresKey ? "使用密钥" : "无需密钥",
                              systemImage: provider.requiresKey ? "key" : "lock.open")
                            .fixedSize()
                    }
                    .foregroundStyle(.secondary)
                    Divider()
                    if provider.models.count > 4 {
                        DisclosureGroup("已添加 \(provider.models.count) 个模型") {
                            modelList(provider)
                        }
                    } else {
                        modelList(provider)
                    }
                }
            }
            Label("密钥保存在 macOS 钥匙串。更换密钥时，网关将短暂重启。", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func modelList(_ provider: Provider) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(provider.models, id: \.self) { name in
                HStack {
                    Text(verbatim: name).font(.body.monospaced()).textSelection(.enabled)
                    Spacer()
                    let ref = ModelRef(provider: provider.id, model: name)
                    if model.settings.route(for: .desktop) == .fixed(ref) {
                        Label("默认", systemImage: "checkmark").foregroundStyle(Color.accentColor).fixedSize()
                    } else if provider.enabled {
                        Button("设为默认") { model.perform { try await model.select(.fixed(ref), for: .desktop) } }
                            .buttonStyle(.link).fixedSize()
                    }
                }
            }
        }
    }

    private func edit(_ provider: Provider) {
        do {
            let key = provider.requiresKey ? try model.providerKey(provider).read() : nil
            navigation.edit = .init(provider: provider, storedKey: key)
        } catch { model.problem = DesktopModel.message(error) }
    }

    private func protocolName(_ api: ProviderAPI) -> String {
        switch api {
        case .chat: "Chat Completions"
        case .responses: "Responses"
        case .messages: "Messages"
        }
    }
}
