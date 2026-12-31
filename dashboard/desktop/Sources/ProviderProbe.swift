import Foundation

// Only fixed, local messages reach the sheet. Providers can echo credentials in
// an HTTP error, a model identifier or even a successful inference response.
struct ProviderIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ProviderDraft {
    var provider: Provider {
        didSet {
            guard !newKey.isEmpty, oldValue.baseURL != provider.baseURL else { return }
            let endpoint = Self.keyEndpoint(provider.baseURL)
            if endpoint == nil || endpoint != Self.keyEndpoint(oldValue.baseURL) {
                newKey = ""
            }
        }
    }
    var modelText: String
    var skipKey = false
    var newKey = ""
    private let storedKey: String?
    private let storedEndpoint: String?

    init(provider: Provider?, storedKey: String?) {
        self.provider = provider ?? Provider(name: "", baseURL: "", models: [])
        modelText = self.provider.models.joined(separator: "\n")
        self.storedKey = provider?.requiresKey == true ? storedKey : nil
        storedEndpoint = Self.keyEndpoint(self.provider.baseURL)
    }

    var baseURL: String {
        get { provider.baseURL }
        set { provider.baseURL = newValue }
    }

    var canReuseKey: Bool {
        storedKey?.isEmpty == false && storedEndpoint != nil && storedEndpoint == Self.keyEndpoint(baseURL)
    }

    // A single host may route different base paths to different tenants.
    private static func keyEndpoint(_ raw: String) -> String? {
        guard let url = try? ProviderProbe.normalizedURL(raw),
              let scheme = url.scheme, let host = url.host else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)\(url.path(percentEncoded: true))"
    }

    var modelIDs: [String] {
        var seen = Set<String>()
        return modelText.components(separatedBy: .newlines.union(CharacterSet(charactersIn: ",，")))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func connection() throws -> ProviderProbe {
        var key: String?
        if !skipKey {
            let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
            key = trimmed.isEmpty ? (canReuseKey ? storedKey : nil) : trimmed
            if provider.requiresKey && key == nil {
                throw ProviderIssue("请填写此地址的 API 密钥，或勾选“无需密钥”。")
            }
        }
        return try ProviderProbe(baseURL: baseURL, api: provider.api, key: key)
    }

    func saveFailure(_ error: Error) -> String {
        let fallback = "保存失败，请检查配置和钥匙串权限。"
        guard let error = error as? DesktopError else { return fallback }
        for key in [newKey, storedKey ?? ""] {
            let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty && error.message.contains(token) { return fallback }
        }
        return error.message
    }

    func resolved() throws -> (Provider, String?) {
        var result = provider
        result.name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.name.isEmpty else { throw ProviderIssue("请填写服务商名称。") }
        let target = try connection()
        result.baseURL = target.baseURL.absoluteString
        result.models = modelIDs
        guard !result.models.isEmpty else { throw ProviderIssue("请添加至少一个模型。") }
        guard result.models.allSatisfy(target.acceptsModel) else {
            throw ProviderIssue("请检查模型 ID，多个 ID 请用逗号或换行分隔。")
        }
        result.requiresKey = target.key != nil
        return (result, target.key)
    }
}

struct ProviderProbe {
    let baseURL: URL
    let api: ProviderAPI
    let key: String?

    init(baseURL: String, api: ProviderAPI, key: String?) throws {
        self.baseURL = try Self.normalizedURL(baseURL)
        self.api = api
        if let key, key.isEmpty || key.utf8.contains(where: { !(33...126).contains($0) }) {
            throw ProviderIssue("请检查 API 密钥，不能包含空格或换行。")
        }
        self.key = key
    }

    static func normalizedURL(_ raw: String) throws -> URL {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = ProviderIssue("请填写完整的 API 基础地址，不含凭据、查询参数或片段。")
        guard !value.contains(where: { "%$\\".contains($0) }),
              var parts = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              value.dropLast(parts.path.count).lowercased() == "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
        else { throw invalid }
        let loopback = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else {
            throw ProviderIssue("请使用 HTTPS。仅本机回环地址可使用 HTTP。")
        }
        if scheme == "https" && !isDNSName(host) {
            throw ProviderIssue("HTTPS 地址请使用域名，以便路由器验证证书。")
        }
        parts.scheme = scheme
        parts.host = host
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw invalid }
        if ["/chat/completions", "/responses", "/messages", "/models"].contains(where: path.hasSuffix) {
            throw ProviderIssue("请填写 API 基础地址，例如 https://api.example.com/v1。")
        }
        parts.path = path.isEmpty ? "/v1" : path
        guard let url = parts.url else { throw invalid }
        return url
    }

    private static func isDNSName(_ host: String) -> Bool {
        guard host.utf8.count <= 253, !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    func acceptsModel(_ id: String) -> Bool {
        !id.isEmpty && !id.contains(where: { "$,，".contains($0) || $0.isWhitespace })
            && id.rangeOfCharacter(from: .controlCharacters) == nil
            && !(key.map { id.contains($0) } ?? false)
    }

    func fetchModels() async throws -> [String] {
        struct Inventory: Decodable {
            struct Model: Decodable {
                let id: String?
                let name: String?
            }
            let data: [Model]?
            let models: [Model]?
        }
        let data = try await exchange(path: "models", limit: 4 << 20)
        guard let list = try? JSONDecoder().decode(Inventory.self, from: data) else {
            throw ProviderIssue("无法读取模型列表，请手动填写模型 ID。")
        }
        let items = (list.data ?? []) + (list.models ?? [])
        let ids = items.compactMap { ($0.id ?? $0.name)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let models = Set(ids.filter(acceptsModel)).sorted()
        guard !models.isEmpty else { throw ProviderIssue("未获取到可用模型，请手动填写模型 ID。") }
        return models
    }

    func test(model: String) async throws {
        guard acceptsModel(model) else { throw ProviderIssue("请先选择有效的测试模型。") }
        let prompt = "Reply OK"
        let path: String
        var body: [String: Any] = ["model": model, "stream": false]
        switch api {
        case .responses:
            path = "responses"
            body["input"] = prompt
            body["max_output_tokens"] = 32
        case .chat, .messages:
            path = api == .chat ? "chat/completions" : "messages"
            body["messages"] = [["role": "user", "content": prompt]]
            let openAI = api == .chat && baseURL.host == "api.openai.com"
            body[openAI ? "max_completion_tokens" : "max_tokens"] = 32
        }
        let data = try await exchange(path: path, limit: 256 << 10, body: body)
        guard hasReply(data) else { throw ProviderIssue("服务未返回有效文本，请检查接口类型或模型。") }
    }

    private func hasReply(_ data: Data) -> Bool {
        typealias Object = [String: Any]
        guard let json = try? JSONSerialization.jsonObject(with: data) as? Object,
              json["error"] == nil || json["error"] is NSNull else { return false }
        func nonempty(_ value: Any?) -> Bool {
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        func hasText(_ value: Any?, type: String) -> Bool {
            (value as? [Object])?.contains { $0["type"] as? String == type && nonempty($0["text"]) } == true
        }
        switch api {
        case .chat:
            let choice = (json["choices"] as? [Object])?.first
            let content = (choice?["message"] as? Object)?["content"]
            return nonempty(content) || hasText(content, type: "text") || nonempty(choice?["text"])
        case .responses:
            return nonempty(json["output_text"]) || (json["output"] as? [Object])?.contains {
                hasText($0["content"], type: "output_text")
            } == true
        case .messages:
            return hasText(json["content"], type: "text")
        }
    }

    func testDecision(model: String) async throws -> String {
        let question: [String: Any] = [
            "type": "choice", "instructions": "Which level of reasoning does this request need?",
            "criteria": ["standard": "A routine command", "advanced": "Multi-step planning or design"],
        ]
        let data = try await exchange(path: nil, limit: 256 << 10, body: [
            "model": model, "state": "How do I show the current Git branch?", "questions": ["tier": question],
        ])
        struct Result: Decodable {
            struct Answer: Decodable { let choice: String }
            let answers: [String: Answer]
        }
        guard let value = try? JSONDecoder().decode(Result.self, from: data).answers["tier"]?.choice,
              ["standard", "advanced"].contains(value) else {
            throw ProviderIssue("决策服务未返回可识别的分级。")
        }
        return value
    }

    private func exchange(path: String?, limit: Int, body: [String: Any]? = nil) async throws -> Data {
        var request = URLRequest(url: path.map { baseURL.appendingPathComponent($0) } ?? baseURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if api == .messages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue(key, forHTTPHeaderField: "x-api-key")
        } else if let key {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ProviderIssue("服务响应无效。") }
            switch http.statusCode {
            case 200..<300: break
            case 300..<400: throw ProviderIssue("服务请求重定向，请直接填写目标 API 地址。")
            case 401, 403: throw ProviderIssue("身份验证失败，请检查密钥与服务权限。")
            case 429:
                if let value = http.value(forHTTPHeaderField: "Retry-After"),
                   let seconds = Int(value), (1...86400).contains(seconds) {
                    throw ProviderIssue("服务暂时限流（HTTP 429），请在 \(seconds) 秒后重试。")
                }
                throw ProviderIssue("服务繁忙或额度不足（HTTP 429），请稍后重试。")
            default: throw ProviderIssue("请求失败（HTTP \(http.statusCode)），请检查地址和接口类型。")
            }
            let tooLarge = ProviderIssue("服务响应过大，已停止读取。")
            guard http.expectedContentLength <= Int64(limit) else { throw tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw tooLarge }
                data.append(byte)
            }
            return data
        } catch let issue as ProviderIssue {
            throw issue
        } catch {
            throw ProviderIssue("无法连接服务，请检查网络和 API 地址。")
        }
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
