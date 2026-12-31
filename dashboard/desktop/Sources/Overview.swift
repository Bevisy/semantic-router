import SwiftUI

struct RouteMenu: View {
    @ObservedObject var model: DesktopModel
    let client: Client
    var configure: () -> Void

    private var current: Route? {
        client == .desktop ? model.settings.route(for: client) : model.settings.routes[client]
    }

    var body: some View {
        Menu {
            if client != .desktop {
                item("跟随默认模型", route: nil)
                Divider()
            }
            if model.settings.decisionReady {
                item("智能路由", route: .automatic)
            } else {
                Button("配置智能路由…", action: configure)
            }
            Divider()
            ForEach(model.settings.providers.filter(\.enabled)) { provider in
                Section(provider.name) {
                    ForEach(provider.models, id: \.self) { name in
                        item(name, route: .fixed(ModelRef(provider: provider.id, model: name)))
                    }
                }
            }
        } label: {
            Text(current == nil ? "跟随默认模型" : model.settings.title(for: client))
                .lineLimit(1).truncationMode(.middle)
        }
        .accessibilityLabel(client.title)
        .help(model.settings.title(for: client))
        .disabled(model.phase.busy || model.settings.models.isEmpty)
    }

    private func item(_ label: String, route: Route?) -> some View {
        Button {
            model.perform { try await model.select(route, for: client) }
        } label: {
            if current == route {
                Label(label, systemImage: "checkmark")
            } else {
                Text(verbatim: label)
            }
        }
    }
}

struct Overview: View {
    @ObservedObject var model: DesktopModel
    @ObservedObject var navigation: Navigation

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack {
                PageTitle(title: "模型路由", detail: "为本机应用和编程助手分配模型。")
                if !model.settings.models.isEmpty { GatewayButton(model: model) }
            }
            if model.settings.models.isEmpty {
                welcome
            } else {
                routes
                recent
            }
        }
        .task { await model.refresh() }
    }

    private var welcome: some View {
        let first = model.settings.providers.isEmpty
        return Panel {
            VStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 90, height: 90)
                Text(first ? "接入第一个服务商" : "启用一个服务商")
                    .font(.title2.weight(.semibold))
                Text(first ? "可连接本机 Magpie、vLLM 或云端 API。\n一个模型就能开始，添加第二个模型后可配置智能路由。"
                           : "所有服务商均已停用。启用后即可启动本地网关。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .lineSpacing(4)
                Button {
                    if first { navigation.edit = .init() } else { navigation.open(.providers) }
                } label: {
                    Label(first ? "添加服务商" : "管理服务商", systemImage: first ? "plus" : "server.rack")
                }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .padding(.top, 5)
            }
            .padding(.vertical, 42).frame(maxWidth: .infinity)
            Divider()
            Label("默认使用固定模型。只有启用智能路由后，请求才会交给决策服务分级。", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var routes: some View {
        Panel {
            HStack {
                Text("客户端模型").font(.headline)
                Spacer()
                Text("\(model.settings.providers.filter(\.enabled).count) 个服务商 · \(model.settings.models.count) 个模型")
                    .foregroundStyle(.secondary)
                Button("管理") { navigation.open(.providers) }
            }
            ForEach(Client.allCases, id: \.self) { client in
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: client.symbol).foregroundStyle(.indigo).font(.title3)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(client.title).fontWeight(.medium)
                        Text(client.alias).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    RouteMenu(model: model, client: client) { navigation.open(.decision) }
                        .frame(maxWidth: 330)
                }
            }
            HStack {
                Text("修改仅影响发往本网关的新请求，不会更改客户端配置。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("接入客户端") { navigation.open(.clients) }
                Button("配置智能路由") { navigation.open(.decision) }
            }
        }
    }

    private var recent: some View {
        Panel {
            HStack {
                Text("最近路由").font(.headline)
                if let history = model.history {
                    Text("当前配置共 \(history.total) 条").foregroundStyle(.secondary)
                }
                Spacer()
                Button("查看请求记录") { navigation.open(.requests) }.disabled(!model.running)
            }
            if let records = model.history?.data, !records.isEmpty {
                ForEach(records) { record in
                    let selected = name(record.selected_model)
                    Divider()
                    HStack(spacing: 12) {
                        Text(time(record.timestamp)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize()
                        Text(verbatim: record.original_model ?? "—").lineLimit(1).truncationMode(.middle)
                            .frame(width: 100, alignment: .leading)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(verbatim: selected).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).help(selected)
                        VStack(alignment: .trailing, spacing: 2) {
                            if let reason = record.fallbackReason {
                                Text("回退到标准").foregroundStyle(.orange).help(reason)
                            } else {
                                Text(["fixed": "固定", "advanced": "高级", "standard": "标准"][record.decision ?? ""] ?? "—")
                                    .foregroundStyle(.secondary)
                            }
                            if let failure = record.failureLabel {
                                Text(failure).foregroundStyle(.red)
                            }
                        }
                        .font(.callout).fixedSize()
                    }
                }
            } else {
                Divider()
                HStack {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    Text(model.running ? "当前配置还没有请求。可在 Playground 发送一条消息。" : "启动网关后，可在这里查看实际选择的模型。")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if model.running {
                        Button("打开 Playground") { navigation.open(.playground) }
                    }
                }
            }
        }
    }

    private func time(_ timestamp: String) -> String {
        let date = (try? Date(timestamp, strategy: .iso8601)) ??
            (try? Date(timestamp, strategy: .iso8601.time(includingFractionalSeconds: true)))
        return date?.formatted(date: .omitted, time: .standard) ?? "—"
    }

    private func name(_ modelID: String?) -> String {
        guard let modelID else { return "—" }
        let ref = model.settings.models.first { RouterConfig.internalName($0) == modelID }
        return ref.map(model.settings.label(for:)) ?? modelID
    }
}
