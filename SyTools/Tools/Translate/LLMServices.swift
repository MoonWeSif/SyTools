import Foundation
import Observation

// MARK: - 厂商

/// 接口协议：绝大多数厂商兼容 OpenAI 的 /chat/completions；Claude 用 Anthropic 自己的 /messages。
nonisolated enum LLMProtocol: String, Codable, Sendable {
    case openAI
    case anthropic
}

/// 内置的厂商预设：地址和推荐模型。模型名会变，设置里可以从厂商那里拉取最新的模型列表。
nonisolated struct LLMProvider: Identifiable, Sendable {
    let id: String
    let name: String
    let protocolKind: LLMProtocol
    let baseURL: String
    let defaultModel: String
    let suggestedModels: [String]
    /// 去哪里拿 API Key。
    let keyPage: String?
    let requiresKey: Bool
    var note: String?

    static let custom = LLMProvider(
        id: "custom", name: "自定义（OpenAI 兼容）", protocolKind: .openAI, baseURL: "", defaultModel: "",
        suggestedModels: [], keyPage: nil, requiresKey: false,
        note: "任何兼容 OpenAI /chat/completions 接口的服务，包括自己搭的转发。"
    )

    static let all: [LLMProvider] = [
        LLMProvider(
            id: "deepseek", name: "DeepSeek", protocolKind: .openAI, baseURL: "https://api.deepseek.com/v1",
            defaultModel: "deepseek-chat", suggestedModels: ["deepseek-chat", "deepseek-reasoner"],
            keyPage: "https://platform.deepseek.com/api_keys", requiresKey: true,
            note: "国内直接可用，中英翻译质量好，价格便宜。deepseek-reasoner 会先思考，更慢。"
        ),
        LLMProvider(
            id: "qwen", name: "通义千问（阿里云百炼）", protocolKind: .openAI, baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            defaultModel: "qwen-plus", suggestedModels: ["qwen-plus", "qwen-turbo", "qwen-max"],
            keyPage: "https://bailian.console.aliyun.com/", requiresKey: true
        ),
        LLMProvider(
            id: "kimi", name: "Kimi（月之暗面）", protocolKind: .openAI, baseURL: "https://api.moonshot.cn/v1",
            defaultModel: "moonshot-v1-8k", suggestedModels: ["moonshot-v1-8k", "moonshot-v1-32k"],
            keyPage: "https://platform.moonshot.cn/console/api-keys", requiresKey: true
        ),
        LLMProvider(
            id: "zhipu", name: "智谱 GLM", protocolKind: .openAI, baseURL: "https://open.bigmodel.cn/api/paas/v4",
            defaultModel: "glm-4-flash", suggestedModels: ["glm-4-flash", "glm-4-plus"],
            keyPage: "https://open.bigmodel.cn/usercenter/apikeys", requiresKey: true
        ),
        LLMProvider(
            id: "doubao", name: "豆包（火山方舟）", protocolKind: .openAI, baseURL: "https://ark.cn-beijing.volces.com/api/v3",
            defaultModel: "", suggestedModels: [],
            keyPage: "https://console.volcengine.com/ark", requiresKey: true,
            note: "模型一栏填控制台里的模型名或接入点 ID。"
        ),
        LLMProvider(
            id: "siliconflow", name: "硅基流动", protocolKind: .openAI, baseURL: "https://api.siliconflow.cn/v1",
            defaultModel: "deepseek-ai/DeepSeek-V3", suggestedModels: ["deepseek-ai/DeepSeek-V3", "Qwen/Qwen2.5-72B-Instruct"],
            keyPage: "https://cloud.siliconflow.cn/account/ak", requiresKey: true
        ),
        LLMProvider(
            id: "openrouter", name: "OpenRouter", protocolKind: .openAI, baseURL: "https://openrouter.ai/api/v1",
            defaultModel: "deepseek/deepseek-chat", suggestedModels: [],
            keyPage: "https://openrouter.ai/keys", requiresKey: true,
            note: "一个 Key 用很多家的模型；国内可能需要代理。"
        ),
        LLMProvider(
            id: "openai", name: "OpenAI", protocolKind: .openAI, baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini", suggestedModels: ["gpt-4o-mini", "gpt-4o"],
            keyPage: "https://platform.openai.com/api-keys", requiresKey: true,
            note: "国内需要代理。"
        ),
        LLMProvider(
            id: "gemini", name: "Google Gemini", protocolKind: .openAI, baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            defaultModel: "gemini-2.5-flash", suggestedModels: ["gemini-2.5-flash"],
            keyPage: "https://aistudio.google.com/apikey", requiresKey: true,
            note: "国内需要代理。"
        ),
        LLMProvider(
            id: "anthropic", name: "Claude（Anthropic）", protocolKind: .anthropic, baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-opus-5-5", suggestedModels: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"],
            keyPage: "https://platform.claude.com/settings/keys", requiresKey: true,
            note: "国内需要代理。Haiku 最便宜最快，Opus 质量最好。"
        ),
        LLMProvider(
            id: "ollama", name: "Ollama（本机模型）", protocolKind: .openAI, baseURL: "http://localhost:11434/v1",
            defaultModel: "qwen2.5:7b", suggestedModels: [],
            keyPage: nil, requiresKey: false,
            note: "在这台 Mac 上运行的模型，不联网、不花钱；需要先装好 Ollama 并下载模型。"
        ),
        custom,
    ]

    static func find(_ id: String) -> LLMProvider {
        all.first { $0.id == id } ?? custom
    }
}

// MARK: - 服务配置

/// 一个大模型服务（厂商 + 地址 + 模型）。API Key 存在钥匙串里，不在这里。
nonisolated struct LLMService: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var providerID: String
    var name: String
    var baseURL: String
    var model: String
    var isEnabled = true

    var provider: LLMProvider { LLMProvider.find(providerID) }
    var protocolKind: LLMProtocol { provider.protocolKind }
    var keychainAccount: String { "llm." + id.uuidString }

    init(id: UUID = UUID(), providerID: String, name: String, baseURL: String, model: String, isEnabled: Bool = true) {
        self.id = id
        self.providerID = providerID
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.isEnabled = isEnabled
    }

    init(provider: LLMProvider) {
        self.init(providerID: provider.id, name: provider.id == LLMProvider.custom.id ? "自定义" : provider.name,
                  baseURL: provider.baseURL, model: provider.defaultModel)
    }
}

/// 服务列表和 Key 存在哪里（单元测试用内存）。
struct LLMServiceStorage {
    var readServices: () -> Data?
    var writeServices: (Data) -> Void
    var readKey: (String) -> String?
    var writeKey: (String, String) -> Void

    static let standard = LLMServiceStorage(
        readServices: { UserDefaults.standard.data(forKey: TranslateSettings.llmServicesKey) },
        writeServices: { UserDefaults.standard.set($0, forKey: TranslateSettings.llmServicesKey) },
        readKey: { Keychain.password(account: $0, service: TranslateSettings.keychainService) },
        writeKey: { Keychain.setPassword($1, account: $0, service: TranslateSettings.keychainService, label: "SyTools 翻译 API Key") }
    )
}

/// 设置里的大模型服务列表。可以加多个；开着、填好 Key 的服务都会参与翻译，排在前面的先显示。
@Observable
final class LLMServiceStore {
    private(set) var services: [LLMService] = []
    /// 改了 Key 后递增，界面据此刷新（Key 不在被观察的属性里）。
    private(set) var keyRevision = 0
    /// 设置里正开着编辑框：同步来的改动等它关了再套用。
    @ObservationIgnored var isEditing = false
    /// 用户改了 Key（编号、是不是清空了）。同步来的不算。
    @ObservationIgnored var onKeyChange: (UUID, Bool) -> Void = { _, _ in }
    @ObservationIgnored private let storage: LLMServiceStorage
    @ObservationIgnored private var keyCache: [String: String] = [:]

    init(storage: LLMServiceStorage = .standard) {
        self.storage = storage
        if let data = storage.readServices(), let decoded = try? JSONDecoder().decode([LLMService].self, from: data) {
            services = decoded
        } else {
            services = [Self.initialService(storage: storage)]
            save()
        }
    }

    /// 第一次：有旧版的单个大模型设置就迁移过来，否则放一个 DeepSeek（填上 Key 就能用）。
    private static func initialService(storage: LLMServiceStorage) -> LLMService {
        let legacyKey = storage.readKey(TranslateSettings.llmKeyAccount) ?? ""
        guard !legacyKey.isEmpty else { return LLMService(provider: LLMProvider.find("deepseek")) }
        let baseURL = TranslateSettings.llmBaseURL
        let provider = LLMProvider.all.first { !$0.baseURL.isEmpty && baseURL.hasPrefix($0.baseURL) } ?? .custom
        var service = LLMService(provider: provider)
        service.baseURL = baseURL
        service.model = TranslateSettings.llmModel
        service.isEnabled = TranslateSettings.llmEnabled
        storage.writeKey(service.keychainAccount, legacyKey)
        storage.writeKey(TranslateSettings.llmKeyAccount, "")
        return service
    }

    /// 开着、配置完整（地址、模型、需要时的 Key）的服务。
    var readyServices: [LLMService] {
        _ = keyRevision // Key 变了也要重新算
        return services.filter { $0.isEnabled && isConfigured($0) }
    }

    func isConfigured(_ service: LLMService) -> Bool {
        LLMAPI.endpoint(service.baseURL, protocolKind: service.protocolKind) != nil
            && !service.model.trimmingCharacters(in: .whitespaces).isEmpty
            && (!service.provider.requiresKey || !apiKey(for: service).isEmpty)
    }

    func insert(_ service: LLMService) {
        guard !services.contains(where: { $0.id == service.id }) else { return update(service) }
        services.append(service)
        save()
    }

    @discardableResult
    func add(_ provider: LLMProvider) -> LLMService {
        let service = LLMService(provider: provider)
        services.append(service)
        save()
        return service
    }

    func update(_ service: LLMService) {
        guard let index = services.firstIndex(where: { $0.id == service.id }), services[index] != service else { return }
        services[index] = service
        save()
    }

    func remove(_ id: UUID) {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return }
        storeKey("", for: services[index])
        services.remove(at: index)
        save()
    }

    /// 上移 / 下移：排在前面的服务的译文先显示，↩ 复制的也是它。
    func move(_ id: UUID, by offset: Int) {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard services.indices.contains(target) else { return }
        services.swapAt(index, target)
        save()
    }

    func apiKey(for service: LLMService) -> String {
        if let cached = keyCache[service.keychainAccount] { return cached }
        let key = storage.readKey(service.keychainAccount) ?? ""
        keyCache[service.keychainAccount] = key
        return key
    }

    func setAPIKey(_ key: String, for service: LLMService) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard apiKey(for: service) != trimmed else { return }
        storeKey(trimmed, for: service)
        onKeyChange(service.id, trimmed.isEmpty)
    }

    private func storeKey(_ key: String, for service: LLMService) {
        storage.writeKey(service.keychainAccount, key)
        keyCache[service.keychainAccount] = key
        keyRevision += 1
    }

    // MARK: - 同步（LLMServiceSync 用）

    /// 放进同步来的 Key，再读回来核对；没存进去就返回 false。
    func applySyncedKey(_ key: String, for service: LLMService) -> Bool {
        storage.writeKey(service.keychainAccount, key)
        let stored = storage.readKey(service.keychainAccount) ?? ""
        keyCache[service.keychainAccount] = stored
        keyRevision += 1
        return stored == key
    }

    /// 放进同步来的服务：有同一个就换掉，没有就加在最后。
    func applySynced(_ service: LLMService) {
        if let index = services.firstIndex(where: { $0.id == service.id }) {
            guard services[index] != service else { return }
            services[index] = service
        } else {
            services.append(service)
        }
        save()
    }

    /// 把几个服务按给定的先后重排，其他服务留在原来的位置。
    func reorder(_ ids: [UUID]) {
        let wanted = Set(ids)
        var next = ids.compactMap { id in services.first { $0.id == id } }.makeIterator()
        let sorted = services.map { wanted.contains($0.id) ? next.next() ?? $0 : $0 }
        guard sorted != services else { return }
        services = sorted
        save()
    }

    /// 复制一份（新编号、带着 Key），插在原来那个后面。Key 没存好就不加，返回 nil。
    func duplicate(_ service: LLMService, key: String, change: (inout LLMService) -> Void = { _ in }) -> LLMService? {
        var copy = service
        copy.id = UUID()
        change(&copy)
        if !key.isEmpty, !applySyncedKey(key, for: copy) { return nil }
        let index = services.firstIndex { $0.id == service.id }.map { $0 + 1 } ?? services.count
        services.insert(copy, at: index)
        save()
        return copy
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(services) else { return }
        storage.writeServices(data)
    }
}

// MARK: - 请求和流式解析

nonisolated enum LLMAPI {
    /// Claude 的接口版本和「被拒绝时自动换模型重试」功能（server-side fallback）。
    static let anthropicVersion = "2026-10-21"
    static let anthropicFallbackBeta = "server-side-fallback-2026-07-01"
    /// 支持 `fallbacks: "default"` 的 Claude 模型（其他模型带上会报错）。
    static let anthropicFallbackModels: Set<String> = [
        "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5",
    ]
    /// 支持 `output_config.effort` 的 Claude 模型前缀（Haiku 4.5、Sonnet 4.5 等旧模型带上会报错）。
    static let anthropicEffortPrefixes = [
        "claude-fable", "claude-mythos", "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5",
        "claude-sonnet-5", "claude-sonnet-4-6", "claude-haiku-5",
    ]

    /// 接口地址：基础地址后面补上 /chat/completions（OpenAI 兼容）或 /messages（Claude）。已经写全了就不再补。
    static func endpoint(_ baseURL: String, protocolKind: LLMProtocol) -> URL? {
        let path = protocolKind == .anthropic ? "/messages" : "/chat/completions"
        guard var base = normalizedBase(baseURL) else { return nil }
        if !base.hasSuffix(path) { base += path }
        return URL(string: base)
    }

    /// 模型列表：基础地址 + /models。
    static func modelsURL(_ baseURL: String, protocolKind: LLMProtocol) -> URL? {
        guard var base = normalizedBase(baseURL) else { return nil }
        for suffix in ["/chat/completions", "/messages"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        return URL(string: base + "/models" + (protocolKind == .anthropic ? "?limit=100" : ""))
    }

    private static func normalizedBase(_ baseURL: String) -> String? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty, let url = URL(string: base), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil
        else { return nil }
        return base
    }

    static func systemPrompt(_ request: TranslateRequest, firstLanguage: String = TranslateSettings.firstLanguage) -> String {
        switch request.mode {
        case .translate:
            let from = request.source.map { "从\(TranslateLanguage.name($0))" } ?? ""
            return "你是专业的翻译引擎。把用户发来的文本\(from)翻译成\(TranslateLanguage.name(request.target))。译文要准确、通顺、符合母语者的表达习惯。只输出译文本身，不要解释、不要加引号或前缀，保留原文的段落和换行；原文是单个词语时给出最常用的译法。"
        case .polish:
            return "你是母语级的写作编辑。把用户发来的文字改写得更自然、地道、通顺，符合母语者的表达习惯；保持原意和语气，使用和原文相同的语言（英文就输出英文，中文就输出中文），保留段落和换行。只输出改写后的文字，不要解释。"
        case .explain:
            let language = TranslateLanguage.name(firstLanguage)
            return "你是语言老师。用\(language)讲解用户发来的这段文字：先给出准确、通顺的\(language)译文（原文是\(language)时给出英文译文），再逐句讲解重要的词汇、短语和语法点，指出容易误解或值得学习的地方。用简洁的 Markdown 条目，不要寒暄。"
        }
    }

    static func makeRequest(_ request: TranslateRequest, service: LLMService, apiKey: String) throws -> URLRequest {
        guard let url = endpoint(service.baseURL, protocolKind: service.protocolKind) else {
            throw TranslateFailure.notConfigured("「\(service.name)」的接口地址不对（设置 › 翻译）。")
        }
        let model = service.model.trimmingCharacters(in: .whitespaces)
        guard !model.isEmpty else { throw TranslateFailure.notConfigured("「\(service.name)」还没填模型（设置 › 翻译）。") }
        if service.provider.requiresKey, apiKey.isEmpty {
            throw TranslateFailure.notConfigured("「\(service.name)」还没填 API Key（设置 › 翻译）。")
        }
        var urlRequest = URLRequest(url: url, timeoutInterval: 60)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let system = systemPrompt(request)
        var body: [String: Any]
        switch service.protocolKind {
        case .openAI:
            if !apiKey.isEmpty { urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            // 不传 temperature：有的模型（推理模型等）只接受默认值。
            body = [
                "model": model,
                "stream": true,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": request.text],
                ],
            ]
        case .anthropic:
            urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
            body = [
                "model": model,
                "max_tokens": 64000,
                "stream": true,
                "system": system,
                "messages": [["role": "user", "content": request.text]],
            ]
            if anthropicEffortPrefixes.contains(where: model.hasPrefix) {
                // 翻译、润色是简单任务，用低档；解释要讲解，用中档。
                body["output_config"] = ["effort": request.mode == .explain ? "medium" : "low"]
            }
            if anthropicFallbackModels.contains(model) {
                urlRequest.setValue(anthropicFallbackBeta, forHTTPHeaderField: "anthropic-beta")
                body["fallbacks"] = "default"
            }
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    static func makeModelsRequest(service: LLMService, apiKey: String) throws -> URLRequest {
        guard let url = modelsURL(service.baseURL, protocolKind: service.protocolKind) else {
            throw TranslateFailure.notConfigured("接口地址不对。")
        }
        var urlRequest = URLRequest(url: url, timeoutInterval: 20)
        switch service.protocolKind {
        case .openAI:
            if !apiKey.isEmpty { urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        case .anthropic:
            urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        }
        return urlRequest
    }

    /// `{"data":[{"id":"…"}, …]}`（OpenAI 兼容和 Claude 都是这个格式）；Ollama 的旧格式 `{"models":[{"name":"…"}]}` 也认。
    static func parseModels(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let list = (json["data"] as? [[String: Any]]) ?? (json["models"] as? [[String: Any]]) ?? []
        let ids = list.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
        return Array(Set(ids)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 接口返回错误时，从返回内容里取出说明。
    static func errorMessage(status: Int, data: Data) -> String {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = ((json?["error"] as? [String: Any])?["message"] as? String)
            ?? (json?["error"] as? String)
            ?? (json?["message"] as? String)
            ?? String(data: data.prefix(300), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        let hint: String
        switch status {
        case 401, 403: hint = "（API Key 不对或没有权限）"
        case 402: hint = "（余额不足）"
        case 404: hint = "（地址或模型名不对）"
        case 429: hint = "（请求太频繁或额度用完）"
        default: hint = ""
        }
        return "接口返回错误 HTTP \(status)\(hint)：\(message)"
    }

    enum StreamEvent: Equatable {
        case text(String)
        case thinking
        case done
        case refused
        case failed(String)
        case ignore
    }

    /// 解析流式返回（SSE）的一行。只看 `data:` 行。
    static func parseStreamLine(_ line: String, protocolKind: LLMProtocol) -> StreamEvent {
        guard line.hasPrefix("data:") else { return .ignore }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .ignore }
        if let error = json["error"] as? [String: Any] {
            return .failed((error["message"] as? String) ?? "接口返回错误。")
        }
        switch protocolKind {
        case .openAI:
            guard let choice = (json["choices"] as? [[String: Any]])?.first else { return .ignore }
            let delta = choice["delta"] as? [String: Any]
            if let text = delta?["content"] as? String, !text.isEmpty { return .text(text) }
            if let reasoning = delta?["reasoning_content"] as? String, !reasoning.isEmpty { return .thinking }
            return .ignore
        case .anthropic:
            switch json["type"] as? String {
            case "content_block_delta":
                let delta = json["delta"] as? [String: Any]
                switch delta?["type"] as? String {
                case "text_delta": return (delta?["text"] as? String).map(StreamEvent.text) ?? .ignore
                case "thinking_delta": return .thinking
                default: return .ignore
                }
            case "message_delta":
                let delta = json["delta"] as? [String: Any]
                return (delta?["stop_reason"] as? String) == "refusal" ? .refused : .ignore
            case "message_stop":
                return .done
            default:
                return .ignore
            }
        }
    }
}

// MARK: - 引擎

/// 用一个大模型服务翻译、润色、解释。流式返回，边生成边显示。
final class LLMTranslateEngine: TranslateEngine {
    let service: LLMService
    private let apiKey: String
    private let session: URLSession

    init(service: LLMService, apiKey: String, session: URLSession = .shared) {
        self.service = service
        self.apiKey = apiKey
        self.session = session
    }

    var id: String { "llm:" + service.id.uuidString }
    var name: String { "\(service.name) · \(service.model)" }
    let isFreeAndFast = false
    var isEnabled: Bool { service.isEnabled }

    func supports(_ mode: TranslateMode) -> Bool { true }

    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
        let urlRequest = try LLMAPI.makeRequest(request, service: service, apiKey: apiKey)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: urlRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw TranslateFailure.server("连不上「\(service.name)」：\(error.localizedDescription)")
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > 64 * 1024 { break }
            }
            throw TranslateFailure.server(LLMAPI.errorMessage(status: status, data: body))
        }

        var text = ""
        stream: for try await line in bytes.lines {
            try Task.checkCancellation()
            switch LLMAPI.parseStreamLine(line, protocolKind: service.protocolKind) {
            case let .text(piece):
                text += piece
                progress(.text(text))
            case .thinking:
                if text.isEmpty { progress(.thinking) }
            case .done:
                break stream
            case .refused:
                throw TranslateFailure.refused
            case let .failed(message):
                throw TranslateFailure.server("「\(service.name)」出错：\(message)")
            case .ignore:
                continue
            }
        }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw TranslateFailure.emptyResult }
        return result
    }

    /// 从厂商那里拉取可用的模型列表。
    static func fetchModels(service: LLMService, apiKey: String, session: URLSession = .shared) async throws -> [String] {
        let request = try LLMAPI.makeModelsRequest(service: service, apiKey: apiKey)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw TranslateFailure.server(LLMAPI.errorMessage(status: status, data: data))
        }
        return LLMAPI.parseModels(data)
    }
}
