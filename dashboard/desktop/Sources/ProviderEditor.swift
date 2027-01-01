import SwiftUI

// Select the property wrapper even on SDKs whose @State macro needs Xcode plugins.
private typealias EditorState<Value> = SwiftUI.State<Value>

struct ProviderPreset: Identifiable {
    let name: String
    let baseURL: String
    var api: ProviderAPI = .chat
    var models: [String] = []
    var requiresKey = true
    var id: String { baseURL }

    static let hosted = ProviderPreset(name: "vLLM Semantic Router", baseURL: "https://app.vllm-sr.ai/v1",
                                       models: ["vllm-sr/auto"])
    static let local = [
        ProviderPreset(name: "Magpie", baseURL: "http://127.0.0.1:3425/v1", requiresKey: false),
        ProviderPreset(name: "vLLM", baseURL: "http://127.0.0.1:8000/v1", requiresKey: false),
        ProviderPreset(name: "Ollama", baseURL: "http://127.0.0.1:11434/v1", requiresKey: false),
    ]
    static let bundled: [ProviderPreset] = {
        guard let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return presets(from: data)
    }()

    func apply(to draft: inout ProviderDraft) { // codespell:ignore inout
        draft.baseURL = baseURL
        draft.provider.name = name
        draft.provider.api = api
        draft.provider.requiresKey = requiresKey
        draft.skipKey = false
        draft.modelText = models.joined(separator: "\n")
    }

    static func presets(from data: Data) -> [ProviderPreset] {
        struct Catalog: Decodable {
            struct Entry: Decodable {
                struct Auth: Decodable {
                    let strategy: String
                    let header: String
                }
                let display_name: String
                let default_base_url: String?
                let default_protocol: String
                let auth: Auth
            }
            let providers: [Entry]
        }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return [] }
        return catalog.providers.compactMap { item -> ProviderPreset? in
            guard let raw = item.default_base_url,
                  let url = try? ProviderProbe.normalizedURL(raw), url.scheme == "https" else { return nil }
            let api: ProviderAPI
            switch (item.default_protocol, item.auth.strategy, item.auth.header.lowercased()) {
            case ("openai/chat-completions@1", "bearer", "authorization"): api = .chat
            case ("openai/responses@1", "bearer", "authorization"): api = .responses
            case ("anthropic/messages@1", "api_key_header", "x-api-key"): api = .messages
            default: return nil
            }
            return ProviderPreset(name: item.display_name, baseURL: url.absoluteString, api: api)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct ProviderEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EditorState private var draft: ProviderDraft
    @EditorState private var discovered: [String] = []
    @EditorState private var picking = false
    @EditorState private var search = ""
    @EditorState private var selection = ""
    @EditorState private var errorMessage = ""
    @EditorState private var successMessage = ""
    @EditorState private var operation: Operation?
    @EditorState private var task: Task<Void, Never>?

    private let adding: Bool
    private let onSave: (Provider, String?) async throws -> Void

    private enum Operation: String {
        case discover = "正在获取模型…"
        case test = "正在测试连接…"
        case save = "正在保存…"
    }

    init(provider: Provider?, storedKey: String?, onSave: @escaping (Provider, String?) async throws -> Void) {
        adding = provider == nil
        _draft = State(initialValue: ProviderDraft(provider: provider, storedKey: storedKey))
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(adding ? "添加服务商" : "编辑服务商").font(.headline)
                Spacer()
                Toggle("启用", isOn: $draft.provider.enabled)
                    .toggleStyle(.switch)
                    .disabled(operation != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            Form {
                Section {
                    connectionFields
                } header: {
                    HStack {
                        Text("服务连接")
                        Spacer()
                        if adding { presets }
                    }
                }
                Section {
                    modelFields
                } header: {
                    HStack {
                        Text("模型")
                        if !draft.modelIDs.isEmpty { hint("已添加 \(draft.modelIDs.count) 个") }
                        Spacer()
                        Button {
                            if discovered.isEmpty { run(.discover) } else { picking = true }
                        } label: {
                            Label(discovered.isEmpty ? "获取模型" : "选择模型", systemImage: "list.bullet")
                        }
                        .popover(isPresented: $picking, arrowEdge: .bottom) { modelPicker }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(operation != nil)
            Divider()
            footer
        }
        .frame(minWidth: 500, idealWidth: 552, maxWidth: 580, minHeight: 340, idealHeight: 412, maxHeight: 412)
        .interactiveDismissDisabled(operation == .save)
        .onDisappear { task?.cancel() }
        .onChange(of: draft.baseURL) { resetDiscovery() }
        .onChange(of: draft.provider.api) { resetDiscovery() }
        .onChange(of: draft.skipKey) { resetDiscovery() }
        .onChange(of: draft.newKey) { resetDiscovery() }
        .onChange(of: draft.modelText) { clearFeedback() }
        .onChange(of: draft.provider.name) { clearFeedback() }
        .onChange(of: selection) { clearFeedback() }
    }

    private var connectionFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            row("名称") {
                TextField("名称", text: $draft.provider.name, prompt: Text("我的模型服务"))
            }
            row("接口类型") {
                Picker("接口类型", selection: $draft.provider.api) {
                    Text("Chat Completions").tag(ProviderAPI.chat)
                    Text("Responses").tag(ProviderAPI.responses)
                    Text("Messages").tag(ProviderAPI.messages)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
            row("基础地址") {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("基础地址", text: $draft.baseURL, prompt: Text(verbatim: "https://api.example.com/v1"))
                        .autocorrectionDisabled()
                    hint("省略路径时使用 /v1。仅本机可用 HTTP。")
                }
            }
            row("API 密钥") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        SecureField("API 密钥", text: $draft.newKey, prompt: Text(keyPrompt))
                            .disabled(draft.skipKey)
                        if draft.provider.requiresKey {
                            Toggle("无需密钥", isOn: $draft.skipKey)
                                .toggleStyle(.checkbox)
                                .fixedSize()
                        }
                    }
                    if draft.skipKey {
                        hint(adding ? "保存后将不使用密钥。" : "保存后将不使用密钥，并移除原有密钥。")
                    } else if draft.provider.requiresKey && !draft.canReuseKey {
                        hint("请输入新密钥或选择无需密钥。")
                    } else {
                        hint("密钥保存在 macOS 钥匙串中。")
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var keyPrompt: String {
        if draft.skipKey { return "不使用密钥" }
        if draft.canReuseKey { return "已保存，留空继续使用" }
        return draft.provider.requiresKey ? "输入 API 密钥" : "无需认证时可留空"
    }

    private var presets: some View {
        Menu {
            Button("vLLM Semantic Router（官方托管）") { ProviderPreset.hosted.apply(to: &draft) }
            Section("本机") {
                ForEach(ProviderPreset.local) { item in
                    Button(item.name) { item.apply(to: &draft) }
                }
            }
            if !ProviderPreset.bundled.isEmpty {
                Menu("更多服务商") {
                    ForEach(ProviderPreset.bundled) { item in
                        Button(item.name) { item.apply(to: &draft) }
                    }
                }
            }
        } label: {
            Label("填入预设", systemImage: "wand.and.stars")
        }
        .fixedSize()
    }

    private var selectedModel: String {
        let ids = draft.modelIDs
        return ids.contains(selection) ? selection : ids.first ?? ""
    }

    private var modelFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            row("模型 ID") {
                TextField("模型 ID", text: $draft.modelText,
                          prompt: Text("手动填写，多个 ID 用逗号或换行分隔"), axis: .vertical)
                    .lineLimit(2...4)
                    .font(.body.monospaced())
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
            row("测试模型") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Menu {
                            ForEach(draft.modelIDs, id: \.self) { id in
                                Button { selection = id } label: {
                                    if id == selectedModel {
                                        Label { Text(verbatim: id) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(verbatim: id)
                                    }
                                }
                            }
                        } label: {
                            Text(verbatim: selectedModel.isEmpty ? "请先添加模型" : selectedModel)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("测试模型")
                        .accessibilityValue(selectedModel)
                        .help(selectedModel)
                        .disabled(draft.modelIDs.isEmpty)
                        Button("测试连接") { run(.test) }
                            .disabled(selectedModel.isEmpty)
                            .fixedSize()
                    }
                    hint("测试会向所选模型发送“Reply OK”，可能产生费用。")
                }
            }
        }
    }

    private var modelPicker: some View {
        VStack(spacing: 12) {
            TextField("搜索模型 ID", text: $search).textFieldStyle(.roundedBorder)
            List(discovered.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { id in
                Toggle(isOn: Binding(get: { draft.modelIDs.contains(id) }, set: { included in
                    var ids = draft.modelIDs.filter { $0 != id }
                    if included { ids.append(id) }
                    draft.modelText = ids.joined(separator: "\n")
                })) {
                    Text(verbatim: id).lineLimit(2).help(id)
                }
                .toggleStyle(.checkbox)
            }
            HStack {
                Button("重新获取") {
                    picking = false
                    run(.discover)
                }
                Spacer()
                hint("已添加 \(draft.modelIDs.count) 个")
                Button("完成") { picking = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 400, height: 320)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).frame(width: 60, alignment: .trailing)
            content()
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let operation {
                ProgressView().controlSize(.small)
                hint(operation.rawValue)
            } else if !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !successMessage.isEmpty {
                Label(successMessage, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
            }
            Spacer(minLength: 4)
            Button("取消") {
                task?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(operation == .save)
            Button("保存") { run(.save) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(operation != nil || picking)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func resetDiscovery() {
        discovered = []
        clearFeedback()
    }

    private func clearFeedback() {
        successMessage = ""
        errorMessage = ""
    }

    private func run(_ action: Operation) {
        guard operation == nil else { return }
        clearFeedback()
        operation = action
        task = Task { @MainActor in
            defer { operation = nil }
            do {
                switch action {
                case .discover:
                    let ids = try await draft.connection().fetchModels()
                    try Task.checkCancellation()
                    discovered = ids
                    search = ""
                    picking = true
                case .test:
                    try await draft.connection().test(model: selectedModel)
                    try Task.checkCancellation()
                    successMessage = "已收到模型回复"
                case .save:
                    let (provider, key) = try draft.resolved()
                    try await onSave(provider, key)
                    dismiss()
                }
            } catch let issue as ProviderIssue {
                errorMessage = issue.message
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = action == .save ? draft.saveFailure(error) : "请求未完成，请重试。"
            }
        }
    }
}
