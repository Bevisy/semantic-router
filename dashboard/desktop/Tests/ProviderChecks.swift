import Foundation
import Network

@main
struct ProviderChecks {
    static func main() async throws {
        try checkDraft()
        try checkPresets()
        let (listener, origin) = try await LoopbackProvider.start()
        defer { listener.cancel() }
        try await checkRequests(origin: origin)
        print("Provider editor checks passed")
    }

    private static func checkDraft() throws {
        let original = Provider(name: " Example ", baseURL: "https://example.invalid/v1", models: ["a"],
                                enabled: false, requiresKey: true)
        var draft = ProviderDraft(provider: original, storedKey: "fixture")
        precondition(draft.newKey.isEmpty && draft.canReuseKey)
        draft.modelText = " a, org/b:8b，c\n \na"
        draft.baseURL = "HTTPS://EXAMPLE.INVALID:443/v1/"
        let (saved, key) = try draft.resolved()
        precondition(saved.id == original.id && saved.name == "Example" && !saved.enabled)
        precondition(saved.models == ["a", "org/b:8b", "c"] && saved.requiresKey && key == "fixture")
        precondition(saved.baseURL == "https://example.invalid:443/v1")
        draft.newKey = "typed-fixture"
        draft.baseURL = "https://example.invalid"
        precondition(draft.canReuseKey && draft.newKey == "typed-fixture")
        for url in ["https://example.invalid/custom/v1", "https://example.invalid/V1",
                    "https://example.invalid:8443/v1", "https://other.invalid/v1"] {
            var changed = draft
            changed.baseURL = url
            precondition(!changed.canReuseKey && changed.newKey.isEmpty)
            precondition((try? changed.connection()) == nil && (try? changed.resolved()) == nil)
        }
        draft.baseURL = "https://example.invalid/custom/v1"
        draft.newKey = "new-fixture"
        precondition(draft.saveFailure(DesktopError("服务商名称重复。")) == "服务商名称重复。")
        precondition(!draft.saveFailure(DesktopError("error: fixture")).contains("fixture"))
        let (_, replacement) = try draft.resolved()
        precondition(replacement == "new-fixture")
        draft.provider.baseURL = "https://example.invalid/custom/v2"
        precondition(draft.newKey.isEmpty && (try? draft.connection()) == nil)
        draft.skipKey = true
        let (noKey, removed) = try draft.resolved()
        precondition(!noKey.requiresKey && removed == nil)

        var custom = ProviderDraft(provider: nil, storedKey: "ignored")
        custom.provider.name = "Local"
        custom.modelText = "chat"
        custom.baseURL = "http://127.0.0.1:8000"
        let (created, blank) = try custom.resolved()
        precondition(created.baseURL == "http://127.0.0.1:8000/v1" && blank == nil)
        custom.baseURL = "http://localhost/tenant/v1/"
        custom.newKey = "typed-fixture"
        custom.baseURL = "HTTP://LOCALHOST:80/tenant/v1"
        precondition(custom.newKey == "typed-fixture")
        custom.newKey = "invalid\nheader"
        precondition((try? custom.connection()) == nil)
        custom.newKey = ""
        for model in ["", "bad model", "$VARIABLE", "bad\u{0000}"] {
            custom.modelText = model
            precondition((try? custom.resolved()) == nil)
        }
        for url in ["http://localhost", "http://[::1]:9000/v1", "https://example.invalid/sub/v1"] {
            _ = try ProviderProbe.normalizedURL(url)
        }
        for url in ["http://example.invalid", "http://localhost.invalid", "ftp://localhost",
                    "https://127.0.0.1", "https://[::1]", "https://-host.invalid", "https://host..invalid",
                    "https://user@example.invalid", "https://example.invalid?token=value",
                    "https://example.invalid/v1#fragment", "https://example.invalid:0",
                    "https://example.invalid:", "https://example.invalid:99999", "https://example.invalid/%20",
                    "https://example.invalid/../path", "https://example.invalid/v1/chat/completions"] {
            precondition((try? ProviderProbe.normalizedURL(url)) == nil)
        }
    }

    private static func checkPresets() throws {
        precondition(ProviderPreset.hosted.models == ["vllm-sr/auto"])
        precondition(ProviderPreset.hosted.baseURL == "https://app.vllm-sr.ai/v1")
        let magpie = ProviderPreset.local.first { $0.name == "Magpie" }
        precondition(magpie?.baseURL == "http://127.0.0.1:3425/v1" && magpie?.requiresKey == false)
        var draft = ProviderDraft(provider: nil, storedKey: "ignored")
        magpie?.apply(to: &draft)
        precondition(!draft.canReuseKey)
        let local = try draft.connection()
        precondition(local.key == nil)
        ProviderPreset.hosted.apply(to: &draft)
        precondition(draft.modelIDs == ["vllm-sr/auto"] && !draft.skipKey)
        let data = Data("""
        {"providers":[
          {"display_name":"Test","default_base_url":"https://example.invalid","default_protocol":"anthropic/messages@1",
           "auth":{"header":"x-api-key","strategy":"api_key_header"}},
          {"display_name":"Decision","default_base_url":"https://example.invalid","default_protocol":"vllm-sr/systemone@1",
           "auth":{"header":"Authorization","strategy":"bearer"}}
        ]}
        """.utf8)
        let presets = ProviderPreset.presets(from: data)
        precondition(presets.count == 1 && presets.first?.api == .messages)
        precondition(presets.first?.baseURL == "https://example.invalid/v1")
        if let path = CommandLine.arguments.dropFirst().first {
            let catalog = try Data(contentsOf: URL(fileURLWithPath: path))
            let entries = ProviderPreset.presets(from: catalog)
            precondition(entries.contains { $0.api == .messages } && entries.contains { $0.api == .chat })
            precondition(entries.count == Set(entries.map(\.id)).count)
        }
    }

    private static func checkRequests(origin: String) async throws {
        func probe(_ path: String, api: ProviderAPI = .chat) throws -> ProviderProbe {
            try ProviderProbe(baseURL: origin + path, api: api, key: "fixture")
        }
        for api in ProviderAPI.allCases {
            let target = try probe("/nested/v1", api: api)
            let ids = try await target.fetchModels()
            precondition(ids == ["a", "org/model:8b"])
            try await target.test(model: ids[1])
        }
        var draft = ProviderDraft(provider: nil, storedKey: nil)
        draft.baseURL = origin + "/nested/v1"
        draft.newKey = "fixture"
        draft.baseURL = origin
        let local = try draft.connection()
        precondition(local.key == nil)
        let ids = try await local.fetchModels()
        precondition(ids == ["public"])
        let decision = try await probe("/v1/systemone").testDecision(model: "vllm-sr/mobius-1")
        precondition(decision == "standard")
        for (path, expected) in [("/redirect", "重定向"), ("/denied", "身份验证"), ("/bad", "无法读取"),
                                 ("/oversize", "响应过大"), ("/empty", "有效文本"), ("/busy", "30 秒")] {
            do {
                let target = try probe(path)
                if path == "/oversize" || path == "/empty" {
                    try await target.test(model: "a")
                } else {
                    _ = try await target.fetchModels()
                }
                preconditionFailure("Bad response accepted")
            } catch let error as ProviderIssue {
                precondition(error.message.contains(expected) && !error.message.contains("fixture"))
            }
        }
    }
}

// Real HTTP on a kernel-assigned loopback port exercises redirects, streamed
// body limits and authentication headers without contacting an upstream.
private enum LoopbackProvider {
    static func start() async throws -> (NWListener, String) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "ProviderChecks")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            receive(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: (listener, "http://127.0.0.1:\(listener.port!.rawValue)"))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func receive(_ connection: NWConnection, prefix: String = "") {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
            guard let data else { connection.cancel(); return }
            let text = prefix + String(decoding: data, as: UTF8.self)
            precondition(text.utf8.count < 32_768)
            let parts = text.components(separatedBy: "\r\n\r\n")
            let headers = parts[0].lowercased()
            let length = headers.components(separatedBy: "\r\n")
                .first { $0.hasPrefix("content-length: ") }.flatMap { Int($0.dropFirst(16)) } ?? 0
            guard parts.count == 2, parts[1].utf8.count == length else {
                receive(connection, prefix: text)
                return
            }
            let response = reply(headers: headers, body: parts[1])
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func reply(headers: String, body: String) -> String {
        let request = headers.components(separatedBy: " http/")[0]
        var status = "200 OK"
        var result = ""
        if request == "get /v1/models" {
            precondition(!headers.contains("authorization:") && !headers.contains("x-api-key:"))
            result = #"{"models":[{"name":"public"}]}"#
        } else {
            let messages = headers.contains("x-api-key: fixture")
            precondition(messages == headers.contains("anthropic-version: 2023-06-01"))
            precondition(messages != headers.contains("authorization: bearer fixture"))
            switch request {
            case "post /v1/systemone":
                precondition(!messages && body.contains("tier") && body.contains("criteria") && body.contains("Git"))
                result = #"{"answers":{"tier":{"type":"choice","choice":"standard"}}}"#
            case "get /nested/v1/models":
                result = #"{"data":[{"id":"org/model:8b"},{"id":"a"},{"id":"a"},{"id":"echo-fixture"}]}"#
            case "get /redirect/models":
                status = "307 Temporary Redirect\r\nLocation: /must-not-follow"
            case "get /denied/models":
                status = "401 Unauthorized"
                result = "fixture"
            case "get /busy/models":
                status = "429 Too Many Requests\r\nRetry-After: 30"
                result = "fixture"
            case "get /bad/models": result = "fixture"
            case "post /oversize/chat/completions": result = String(repeating: "x", count: (256 << 10) + 1)
            case "post /empty/chat/completions": result = #"{"error":{"message":"fixture"}}"#
            default:
                precondition(request.hasPrefix("post /nested/v1/"))
                let json = try! JSONSerialization.jsonObject(with: Data(body.utf8)) as! [String: Any]
                precondition(json["model"] as? String == "org/model:8b" && json["stream"] as? Bool == false)
                if request.hasSuffix("/responses") {
                    precondition(!messages && json["input"] as? String == "Reply OK" && json["max_output_tokens"] as? Int == 32)
                    result = #"{"output":[{"content":[{"type":"output_text","text":"OK"}]}]}"#
                } else {
                    let prompt = json["messages"] as? [[String: String]]
                    precondition(prompt == [["role": "user", "content": "Reply OK"]] && json["max_tokens"] as? Int == 32)
                    if messages {
                        precondition(request.hasSuffix("/messages"))
                        result = #"{"content":[{"type":"text","text":"OK"}]}"#
                    } else {
                        precondition(request.hasSuffix("/chat/completions"))
                        result = #"{"choices":[{"message":{"content":"OK"}}]}"#
                    }
                }
            }
        }
        return "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Type: application/json\r\n\r\n\(result)"
    }
}
