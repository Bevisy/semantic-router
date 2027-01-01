import SwiftUI

struct ClientsView: View {
    @ObservedObject var model: DesktopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageTitle(title: "客户端", detail: "按需创建独立入口。现有客户端的默认设置保持不变。")
            client(.codex, connected: model.codexConnected,
                   detail: "创建 vsr-desktop.config.toml，使用独立的 Responses 配置。",
                   command: "codex --profile vsr-desktop")
            client(.claude, connected: model.claudeConnected,
                   detail: "创建专用启动器。启动器使用 Messages 接口，跳过用户和项目设置。",
                   command: quoted(model.storage.directory.appendingPathComponent("claude-vsr")))
            client(.pi, connected: model.piConnected,
                   detail: "创建专用启动器，在独立的 Pi 目录中使用 Chat Completions 接口。",
                   command: quoted(model.storage.directory.appendingPathComponent("pi-vsr")))
            Panel {
                Label("其他应用", systemImage: "network").font(.headline)
                Text("支持 Chat Completions、Responses 和 Messages。使用默认入口 vsr/desktop。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                value("API 地址", model.gateway)
                value("读取密钥", "cat " + quoted(model.storage.directory.appendingPathComponent("gateway.key")))
                Text("首次启动网关或创建客户端入口时生成本地密钥。请在终端运行读取命令，勿分享输出。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("打开 vSR Desktop 时自动启动网关", isOn: Binding(get: { model.settings.startOnOpen }, set: { enabled in
                model.perform { try await model.setStartOnOpen(enabled) }
            }))
        }
        .onAppear { model.refreshClients() }
        .disabled(model.phase.busy)
    }

    private func client(_ client: Client, connected: Bool, detail: String, command: String) -> some View {
        Panel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label(client.title, systemImage: client.symbol).font(.headline)
                    Text(client.alias).font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                if connected {
                    Label("已配置", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }
                Button(connected ? "移除入口" : (client == .codex ? "创建配置" : "创建启动器")) {
                    model.setClient(client, connected: !connected)
                }
            }
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if connected { value("启动命令", command) }
        }
    }

    private func value(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).fontWeight(.medium)
                Spacer()
                CopyButton(value: text)
            }
            Text(verbatim: text).font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func quoted(_ file: URL) -> String {
        "'" + file.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
