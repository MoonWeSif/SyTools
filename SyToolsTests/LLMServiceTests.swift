import Foundation
import Testing
@testable import SyTools

/// 内存里的服务列表和 Key（测试不碰真实的偏好设置和钥匙串）。
final class MemoryLLMStorage {
    var servicesData: Data?
    var keys: [String: String] = [:]

    var storage: LLMServiceStorage {
        LLMServiceStorage(
            readServices: { self.servicesData },
            writeServices: { self.servicesData = $0 },
            readKey: { self.keys[$0] },
            writeKey: { account, key in
                if key.isEmpty { self.keys[account] = nil } else { self.keys[account] = key }
            }
        )
    }
}

/// 拦截网络请求，按测试给的内容回应（大模型接口的流式返回）。
final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        let (status, data) = Self.handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private func body(_ request: URLRequest) throws -> [String: Any] {
    try #require(request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
}

private let deepseek = LLMService(provider: LLMProvider.find("deepseek"))

private func claude(_ model: String) -> LLMService {
    var service = LLMService(provider: LLMProvider.find("anthropic"))
    service.model = model
    return service
}

@Suite("大模型：厂商预设和请求")
struct LLMRequestTests {
    @Test func providerPresetsAreUsable() {
        let ids = LLMProvider.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.first == "deepseek")
        for provider in LLMProvider.all where provider.id != LLMProvider.custom.id {
            #expect(LLMAPI.endpoint(provider.baseURL, protocolKind: provider.protocolKind) != nil, "\(provider.id)")
        }
        let anthropic = LLMProvider.find("anthropic")
        #expect(anthropic.protocolKind == .anthropic)
        #expect(anthropic.defaultModel == "claude-opus-5-5")
        #expect(LLMProvider.find("unknown").id == LLMProvider.custom.id)
    }

    @Test func endpointsAndModelListURLs() {
        #expect(LLMAPI.endpoint("https://api.deepseek.com/v1/", protocolKind: .openAI)?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        #expect(LLMAPI.endpoint("https://x.ai/v1/chat/completions", protocolKind: .openAI)?.absoluteString == "https://x.ai/v1/chat/completions")
        #expect(LLMAPI.endpoint("https://api.anthropic.com/v1", protocolKind: .anthropic)?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(LLMAPI.endpoint("http://localhost:11434/v1", protocolKind: .openAI)?.absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(LLMAPI.endpoint("ftp://x/v1", protocolKind: .openAI) == nil)
        #expect(LLMAPI.endpoint("  ", protocolKind: .openAI) == nil)
        #expect(LLMAPI.endpoint("not a url", protocolKind: .openAI) == nil)
        #expect(LLMAPI.modelsURL("https://x.ai/v1/chat/completions", protocolKind: .openAI)?.absoluteString == "https://x.ai/v1/models")
        #expect(LLMAPI.modelsURL("https://api.anthropic.com/v1/", protocolKind: .anthropic)?.absoluteString == "https://api.anthropic.com/v1/models?limit=100")
    }

    @Test func openAICompatibleRequest() throws {
        let request = try LLMAPI.makeRequest(TranslateRequest(text: "Hello", source: "en", target: "zh-Hans"), service: deepseek, apiKey: "sk-test")
        #expect(request.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
        let json = try body(request)
        #expect(json["model"] as? String == "deepseek-chat")
        #expect(json["stream"] as? Bool == true)
        // 不传 temperature：有的模型只接受默认值。
        #expect(json["temperature"] == nil)
        let messages = try #require(json["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["system", "user"])
        #expect(messages[0]["content"]?.contains("从英语") == true)
        #expect(messages[0]["content"]?.contains("翻译成简体中文") == true)
        #expect(messages[1]["content"] == "Hello")
    }

    @Test func promptsDifferByMode() {
        let translate = LLMAPI.systemPrompt(TranslateRequest(text: "x", source: "en", target: "zh-Hans"))
        let polish = LLMAPI.systemPrompt(TranslateRequest(text: "x", source: "en", target: "zh-Hans", mode: .polish))
        let explain = LLMAPI.systemPrompt(TranslateRequest(text: "x", source: "en", target: "zh-Hans", mode: .explain), firstLanguage: "zh-Hans")
        #expect(translate.contains("翻译成简体中文"))
        #expect(polish.contains("相同的语言"))
        #expect(!polish.contains("翻译成"))
        #expect(explain.contains("用简体中文讲解"))
        #expect(explain.contains("Markdown"))
    }

    @Test func claudeRequestUsesMessagesAPI() throws {
        let request = try LLMAPI.makeRequest(TranslateRequest(text: "Hello", source: "en", target: "zh-Hans"), service: claude("claude-opus-5-5"), apiKey: "sk-ant")
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        let json = try body(request)
        #expect(json["model"] as? String == "claude-opus-5-5")
        #expect(json["max_tokens"] as? Int == 64000)
        #expect(json["stream"] as? Bool == true)
        #expect(json["fallbacks"] as? String == "default")
        #expect((json["system"] as? String)?.contains("翻译成简体中文") == true)
        #expect(json["temperature"] == nil)
        #expect(json["thinking"] == nil)
        #expect((json["output_config"] as? [String: String])?["effort"] == "low")
        let messages = try #require(json["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "Hello"]])

        // 解释用中档；Haiku 5.5 不支持服务端换模型重试，不带；Haiku 4.5 不支持 effort，不带。
        let explain = try body(LLMAPI.makeRequest(TranslateRequest(text: "x", source: "en", target: "zh-Hans", mode: .explain), service: claude("claude-opus-5-5"), apiKey: "k"))
        #expect((explain["output_config"] as? [String: String])?["effort"] == "medium")
        let haiku = try LLMAPI.makeRequest(TranslateRequest(text: "x", source: "en", target: "zh-Hans"), service: claude("claude-haiku-5-5"), apiKey: "k")
        #expect(haiku.value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect(try body(haiku)["fallbacks"] == nil)
        #expect(try body(haiku)["output_config"] != nil)
        let oldHaiku = try body(LLMAPI.makeRequest(TranslateRequest(text: "x", source: "en", target: "zh-Hans"), service: claude("claude-haiku-4-5"), apiKey: "k"))
        #expect(oldHaiku["output_config"] == nil)
    }

    @Test func incompleteServicesAreRejectedWithReasons() {
        var noModel = deepseek
        noModel.model = " "
        var badURL = deepseek
        badURL.baseURL = "api.deepseek.com"
        var ollama = LLMService(provider: LLMProvider.find("ollama"))
        ollama.model = "qwen2.5:7b"
        let request = TranslateRequest(text: "x", source: nil, target: "en")
        #expect(throws: TranslateFailure.self) { try LLMAPI.makeRequest(request, service: deepseek, apiKey: "") }
        #expect(throws: TranslateFailure.self) { try LLMAPI.makeRequest(request, service: noModel, apiKey: "k") }
        #expect(throws: TranslateFailure.self) { try LLMAPI.makeRequest(request, service: badURL, apiKey: "k") }
        // 本机模型不需要 Key。
        #expect((try? LLMAPI.makeRequest(request, service: ollama, apiKey: ""))?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func modelListsAndErrorMessages() {
        let openAI = Data(#"{"object":"list","data":[{"id":"deepseek-reasoner"},{"id":"deepseek-chat"},{"id":"deepseek-chat"}]}"#.utf8)
        #expect(LLMAPI.parseModels(openAI) == ["deepseek-chat", "deepseek-reasoner"])
        let ollama = Data(#"{"models":[{"name":"qwen2.5:7b"}]}"#.utf8)
        #expect(LLMAPI.parseModels(ollama) == ["qwen2.5:7b"])
        #expect(LLMAPI.parseModels(Data("oops".utf8)).isEmpty)

        let unauthorized = LLMAPI.errorMessage(status: 401, data: Data(#"{"error":{"message":"Authentication Fails"}}"#.utf8))
        #expect(unauthorized.contains("HTTP 401"))
        #expect(unauthorized.contains("API Key 不对"))
        #expect(unauthorized.contains("Authentication Fails"))
        #expect(LLMAPI.errorMessage(status: 402, data: Data()).contains("余额不足"))
        #expect(LLMAPI.errorMessage(status: 404, data: Data("not found".utf8)).contains("not found"))
    }

    @Test func parsesOpenAIStreamLines() {
        func parse(_ line: String) -> LLMAPI.StreamEvent { LLMAPI.parseStreamLine(line, protocolKind: .openAI) }
        #expect(parse(#"data: {"choices":[{"delta":{"content":"你好"}}]}"#) == .text("你好"))
        #expect(parse(#"data: {"choices":[{"delta":{"reasoning_content":"想一想"}}]}"#) == .thinking)
        #expect(parse(#"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#) == .ignore)
        #expect(parse("data: [DONE]") == .done)
        #expect(parse(": keep-alive") == .ignore)
        #expect(parse("") == .ignore)
        #expect(parse(#"data: {"error":{"message":"rate limited"}}"#) == .failed("rate limited"))
    }

    @Test func parsesClaudeStreamLines() {
        func parse(_ line: String) -> LLMAPI.StreamEvent { LLMAPI.parseStreamLine(line, protocolKind: .anthropic) }
        #expect(parse("event: content_block_delta") == .ignore)
        #expect(parse(#"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello"}}"#) == .text("Hello"))
        #expect(parse(#"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}"#) == .thinking)
        #expect(parse(#"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#) == .refused)
        #expect(parse(#"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#) == .ignore)
        #expect(parse(#"data: {"type":"message_stop"}"#) == .done)
        #expect(parse(#"data: {"type":"ping"}"#) == .ignore)
        #expect(parse(#"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#) == .failed("Overloaded"))
    }
}

@Suite("大模型：流式翻译（模拟接口）", .serialized)
struct LLMStreamingTests {
    @Test func openAIStreamReportsProgressAndResult() async throws {
        MockURLProtocol.handler = { _ in
            let lines = [
                #"data: {"choices":[{"delta":{"role":"assistant","content":""}}]}"#,
                #"data: {"choices":[{"delta":{"content":"敏捷的"}}]}"#,
                ": keep-alive",
                #"data: {"choices":[{"delta":{"content":"狐狸"}}]}"#,
                "data: [DONE]",
            ]
            return (200, Data((lines.joined(separator: "\n\n") + "\n\n").utf8))
        }
        let engine = LLMTranslateEngine(service: deepseek, apiKey: "sk-test", session: MockURLProtocol.session())
        var partials: [String] = []
        let result = try await engine.translate(TranslateRequest(text: "quick fox", source: "en", target: "zh-Hans")) { progress in
            if case let .text(text) = progress { partials.append(text) }
        }
        #expect(result == "敏捷的狐狸")
        #expect(partials == ["敏捷的", "敏捷的狐狸"])
        #expect(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(engine.supports(.polish) && engine.supports(.explain))
    }

    @Test func httpErrorsCarryTheServerMessage() async {
        MockURLProtocol.handler = { _ in (401, Data(#"{"error":{"message":"Invalid API key"}}"#.utf8)) }
        let engine = LLMTranslateEngine(service: deepseek, apiKey: "sk-wrong", session: MockURLProtocol.session())
        do {
            _ = try await engine.translate(TranslateRequest(text: "x", source: "en", target: "zh-Hans"))
            Issue.record("应该抛错")
        } catch let failure as TranslateFailure {
            #expect(failure.localizedDescription.contains("HTTP 401"))
            #expect(failure.localizedDescription.contains("Invalid API key"))
        } catch {
            Issue.record("错误类型不对：\(error)")
        }
    }

    @Test func claudeRefusalAndEmptyStreams() async {
        MockURLProtocol.handler = { _ in
            let lines = [
                "event: message_start",
                #"data: {"type":"message_start","message":{"id":"msg_1"}}"#,
                "event: message_delta",
                #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#,
            ]
            return (200, Data((lines.joined(separator: "\n") + "\n").utf8))
        }
        let engine = LLMTranslateEngine(service: claude("claude-opus-5-5"), apiKey: "sk-ant", session: MockURLProtocol.session())
        await #expect(throws: TranslateFailure.refused) {
            try await engine.translate(TranslateRequest(text: "x", source: "en", target: "zh-Hans"))
        }

        MockURLProtocol.handler = { _ in (200, Data("data: [DONE]\n\n".utf8)) }
        let empty = LLMTranslateEngine(service: deepseek, apiKey: "k", session: MockURLProtocol.session())
        await #expect(throws: TranslateFailure.emptyResult) {
            try await empty.translate(TranslateRequest(text: "x", source: "en", target: "zh-Hans"))
        }
    }

    @Test func fetchesModelList() async throws {
        MockURLProtocol.handler = { request in
            #expect(request.url?.absoluteString == "https://api.deepseek.com/v1/models")
            return (200, Data(#"{"data":[{"id":"deepseek-chat"},{"id":"deepseek-reasoner"}]}"#.utf8))
        }
        let models = try await LLMTranslateEngine.fetchModels(service: deepseek, apiKey: "k", session: MockURLProtocol.session())
        #expect(models == ["deepseek-chat", "deepseek-reasoner"])
    }
}

@Suite("大模型：服务列表")
struct LLMServiceStoreTests {
    @Test func firstLaunchCreatesDeepSeekWaitingForKey() {
        let memory = MemoryLLMStorage()
        let store = LLMServiceStore(storage: memory.storage)
        #expect(store.services.map(\.providerID) == ["deepseek"])
        #expect(store.readyServices.isEmpty)
        #expect(memory.servicesData != nil)

        let deepseek = store.services[0]
        store.setAPIKey("  sk-abc \n", for: deepseek)
        #expect(memory.keys[deepseek.keychainAccount] == "sk-abc")
        #expect(store.readyServices.map(\.id) == [deepseek.id])

        // 重新读一遍：服务和 Key 都还在。
        let reloaded = LLMServiceStore(storage: memory.storage)
        #expect(reloaded.services == store.services)
        #expect(reloaded.apiKey(for: deepseek) == "sk-abc")
    }

    @Test func addUpdateMoveRemove() {
        let memory = MemoryLLMStorage()
        let store = LLMServiceStore(storage: memory.storage)
        let claude = store.add(LLMProvider.find("anthropic"))
        var ollama = LLMService(provider: LLMProvider.find("ollama"))
        store.insert(ollama)
        #expect(store.services.map(\.providerID) == ["deepseek", "anthropic", "ollama"])
        // 本机模型不需要 Key，开着就能用。
        #expect(store.readyServices.map(\.providerID) == ["ollama"])

        ollama.isEnabled = false
        store.update(ollama)
        #expect(store.readyServices.isEmpty)

        store.move(claude.id, by: -1)
        #expect(store.services.map(\.providerID) == ["anthropic", "deepseek", "ollama"])
        store.move(claude.id, by: -1)
        #expect(store.services.first?.providerID == "anthropic")

        store.setAPIKey("sk-ant", for: claude)
        store.remove(claude.id)
        #expect(store.services.map(\.providerID) == ["deepseek", "ollama"])
        #expect(memory.keys[claude.keychainAccount] == nil)
    }

    @Test func legacySingleServiceIsMigrated() {
        let memory = MemoryLLMStorage()
        memory.keys[TranslateSettings.llmKeyAccount] = "sk-legacy"
        let store = LLMServiceStore(storage: memory.storage)
        let service = store.services[0]
        #expect(store.services.count == 1)
        #expect(store.apiKey(for: service) == "sk-legacy")
        #expect(memory.keys[TranslateSettings.llmKeyAccount] == nil)
    }

    @Test func serviceEnginesComeBeforeSystemTranslation() {
        let memory = MemoryLLMStorage()
        let service = TranslateService(historyURL: nil, llmStorage: memory.storage)
        #expect(!service.hasReadyLLM)
        // macOS 15 上没有系统翻译，只有大模型。
        let system = SystemCompatibility.hasSystemTranslation ? ["apple"] : []
        #expect(service.engines.map(\.id) == system)

        let deepseek = service.llmServices.services[0]
        service.llmServices.setAPIKey("sk-1", for: deepseek)
        #expect(service.hasReadyLLM)
        #expect(service.engines.map(\.id) == ["llm:" + deepseek.id.uuidString] + system)
        #expect(service.engines.first?.name == "DeepSeek · deepseek-chat")
    }
}

@Suite("翻译：模式和流式显示")
struct TranslateModeTests {
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class Engine: TranslateEngine {
        let id: String
        let name: String
        let isEnabled = true
        let isFreeAndFast: Bool
        let modes: Set<TranslateMode>
        /// 每次报告进度后立刻读一下界面上的状态（同步读取，不靠计时，测试结果稳定）。
        var probe: (() -> TranslateModel.EngineResult.State?)?
        var observed: [TranslateModel.EngineResult.State] = []
        var calls: [TranslateRequest] = []

        init(id: String, modes: Set<TranslateMode>, free: Bool) {
            self.id = id
            self.name = id
            self.modes = modes
            self.isFreeAndFast = free
        }

        func supports(_ mode: TranslateMode) -> Bool { modes.contains(mode) }

        func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
            calls.append(request)
            for step in [TranslateProgress.thinking, .text("Part"), .text("Part two")] {
                progress(step)
                if let state = probe?() { observed.append(state) }
                try await Task.sleep(for: .milliseconds(5))
            }
            return "Part two."
        }
    }

    @Test func streamingStatesThenDone() async {
        let llm = Engine(id: "llm", modes: Set(TranslateMode.allCases), free: false)
        let model = TranslateModel(engines: { [llm] }, lookUpWord: { _ in nil })
        llm.probe = { model.results.first?.state }
        model.load("some text")
        await waitUntil { model.isComplete }
        #expect(llm.observed == [.thinking, .streaming("Part"), .streaming("Part two")])
        #expect(model.results.first?.state == .done("Part two."))
        #expect(model.bestResult == "Part two.")
    }

    @Test func polishAndExplainOnlyUseCapableEngines() async {
        let llm = Engine(id: "llm", modes: Set(TranslateMode.allCases), free: false)
        let apple = Engine(id: "apple", modes: [.translate], free: true)
        let model = TranslateModel(engines: { [llm, apple] }, lookUpWord: { _ in nil })
        model.load("make this better", mode: .polish)
        await waitUntil { model.isComplete }
        #expect(model.results.map(\.id) == ["llm"])
        #expect(llm.calls.last?.mode == .polish)
        #expect(apple.calls.isEmpty)

        // 切模式立即重新处理。
        model.mode = .translate
        await waitUntil { model.isComplete && model.results.count == 2 }
        #expect(model.results.map(\.id) == ["llm", "apple"])
        #expect(llm.calls.last?.mode == .translate)
    }

    @Test func polishWithoutLLMAsksForSetup() async {
        let apple = Engine(id: "apple", modes: [.translate], free: true)
        let model = TranslateModel(engines: { [apple] }, lookUpWord: { _ in nil })
        model.load("hello", mode: .explain)
        await waitUntil { model.isComplete }
        guard case let .needsSetup(message) = model.results.first?.state else {
            Issue.record("应该提示去设置大模型")
            return
        }
        #expect(message.contains("解释需要大模型"))
        // 互换语言只在翻译模式下有效。
        model.swapLanguages()
        #expect(model.input == "hello")
    }

    @Test func historyKeepsOneEntryPerTextAndMode() {
        let history = TranslateHistory(fileURL: nil)
        history.add(text: "hello", result: "你好", source: "en", target: "zh-Hans")
        history.add(text: "hello", result: "Hello!", source: "en", target: "zh-Hans", mode: .polish)
        history.add(text: "hello", result: "您好", source: "en", target: "zh-Hans")
        #expect(history.entries.map(\.result) == ["您好", "Hello!"])
        #expect(history.entries.map(\.mode) == [.translate, .polish])
        history.remove(history.entries[0].id)
        #expect(history.entries.map(\.result) == ["Hello!"])
    }
}
