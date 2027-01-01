import SwiftUI

struct DecisionView: View {
    @ObservedObject var model: DesktopModel
    @ObservedObject var navigation: Navigation
    @UIState private var standard: ModelRef?
    @UIState private var advanced: ModelRef?
    @UIState private var newKey = ""
    @UIState private var saved = false
    @UIState private var testing = false
    @UIState private var feedback = ""
    @UIState private var failure = ""
    @UIState private var clearing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageTitle(title: "智能路由", detail: "由 MOBIUS-1 判断任务难度，再把请求发送到选定的模型。")
            Panel {
                Label("决策服务", systemImage: "cloud").font(.headline)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: model.settings.decisionModel).font(.callout.monospaced())
                    Text(verbatim: model.settings.decisionEndpoint)
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Divider()
                keyControls
                Text("测试只发送一条示例 Git 问题。保存时，密钥会写入本机钥匙串。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !feedback.isEmpty { Label(feedback, systemImage: "checkmark.circle").foregroundStyle(.green) }
                if !failure.isEmpty { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            }
            Panel {
                HStack {
                    Label("模型分级", systemImage: "arrow.triangle.branch").font(.headline)
                    Spacer()
                    let auto = Client.allCases.filter { model.settings.route(for: $0) == .automatic }
                    Text(auto.isEmpty ? "尚未启用" : "适用于" + auto.map(\.title).joined(separator: "、"))
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                if model.settings.models.count < 2 {
                    HStack {
                        Text("智能路由需要两个可用模型，可来自同一服务商。")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("管理服务商") { navigation.open(.providers) }
                            .fixedSize()
                    }
                } else {
                    row("标准模型", note: "常规问题、简单修改或决策服务不可用时", choice: $standard)
                    row("高级模型", note: "架构设计、多步推理或复杂审查", choice: $advanced)
                    if standard == advanced {
                        Text("请选择两个不同的模型。").font(.callout).foregroundStyle(.orange)
                    }
                }
            }
            Label {
                Text("智能路由会将本轮用户输入的最多 4,096 字节发给上方决策服务。重复输入和工具续接可能复用已有决策。固定模型不调用决策服务。")
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "hand.raised")
            }
            .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("保存分级") { save(activate: false) }
                Button("保存并设为默认") { save(activate: true) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .disabled(standard == nil || advanced == nil || standard == advanced)
        }
        .disabled(model.phase.busy || testing)
        .onAppear { load() }
        .confirmationDialog("移除智能路由配置和已保存的决策密钥？", isPresented: $clearing, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                clearFeedback()
                model.perform {
                    try await model.clearDecision()
                    newKey = ""
                    load()
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var keyControls: some View {
        let field = SecureField(saved ? "已保存在钥匙串，留空继续使用" : "输入决策服务的密钥", text: editing($newKey))
            .textFieldStyle(.roundedBorder)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text("API 密钥")
                field.frame(minWidth: 230)
                keyActions
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("API 密钥")
                field
                HStack {
                    Spacer()
                    keyActions
                }
            }
        }
    }

    private var keyActions: some View {
        HStack {
            if testing { ProgressView().controlSize(.small) }
            Button("测试决策") { test() }
                .disabled(trimmedKey.isEmpty && !saved && model.settings.decisionRequiresKey)
            if saved {
                Button(role: .destructive) { clearing = true } label: {
                    Image(systemName: "trash")
                }
                .help("移除决策配置及密钥")
                .accessibilityLabel("移除决策配置及密钥")
            }
        }
        .fixedSize()
    }

    private func row(_ name: String, note: String, choice: Binding<ModelRef?>) -> some View {
        let description = VStack(alignment: .leading, spacing: 4) {
            Text(name).fontWeight(.medium)
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
        let picker = Picker(name, selection: editing(choice)) {
            Text("请选择").tag(ModelRef?.none)
            ForEach(model.settings.models) { ref in
                Text(verbatim: model.settings.label(for: ref)).tag(Optional(ref))
            }
        }
        .pickerStyle(.menu).labelsHidden()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                description.fixedSize()
                Spacer()
                picker.frame(width: 310)
            }
            VStack(alignment: .leading, spacing: 8) {
                description
                picker.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var trimmedKey: String { newKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func editing<Value: Equatable>(_ field: Binding<Value>) -> Binding<Value> {
        Binding(get: { field.wrappedValue }, set: { value in
            guard value != field.wrappedValue else { return }
            field.wrappedValue = value
            clearFeedback()
        })
    }

    private func clearFeedback() {
        feedback = ""
        failure = ""
    }

    private func load() {
        standard = model.settings.standard ?? model.settings.models.first
        advanced = model.settings.advanced ?? model.settings.models.first { $0 != standard }
        do { saved = try model.decisionKey.read()?.isEmpty == false }
        catch {
            saved = false
            failure = DesktopModel.message(error)
        }
    }

    private func test() {
        testing = true
        clearFeedback()
        Task {
            defer { testing = false }
            do {
                let key = trimmedKey.isEmpty ? try model.decisionKey.read() : trimmedKey
                let probe = try ProviderProbe(baseURL: model.settings.decisionEndpoint, api: .chat, key: key)
                let result = try await probe.testDecision(model: model.settings.decisionModel)
                feedback = result == "standard" ? "连接成功，示例任务判为标准。" : "连接成功，示例任务判为高级。"
            } catch {
                failure = (error as? ProviderIssue)?.message ?? DesktopModel.message(error)
            }
        }
    }

    private func save(activate: Bool) {
        guard let standard, let advanced else { return }
        clearFeedback()
        model.perform {
            try await model.configureDecision(standard: standard, advanced: advanced, newKey: newKey, activate: activate)
            newKey = ""
            load()
            if activate { navigation.open(.overview) }
            else if failure.isEmpty { feedback = "分级已保存，可在概览或菜单栏中启用。" }
        }
    }
}
