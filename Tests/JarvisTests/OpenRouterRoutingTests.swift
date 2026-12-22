import Foundation
import XCTest
@testable import JarvisCore

final class OpenRouterRoutingTests: XCTestCase {
    private let deepSeek = "deepseek/deepseek-v4.1-flash-1214"

    /// Lists as OpenRouter publishes them: GLM and DeepSeek are open weights with ZDR endpoints, Gemini is closed
    /// with one, Haiku has ZDR endpoints on Vertex and Bedrock but Anthropic's own endpoint keeps prompts.
    private let lists = OpenRouterModelPrivacy(
        zeroRetentionModelIDs: ["deepseek/deepseek-v4.1-flash-1214", "z-ai/glm-5.4", "google/gemini-3.8-flash", "anthropic/claude-haiku-5.5"],
        openWeightModelIDs: ["deepseek/deepseek-v4.1-flash-1214", "z-ai/glm-5.4", "moonshotai/kimi-k3.1-pro"],
        fetchedAt: Date()
    )

    private func payload(model: String, baseURL: String?, routing: OpenRouterRouting = .off) -> LLMRequestPayload {
        var p = LLMRequestPayload(
            systemPrompt: "sys",
            messages: [ConversationMessage(role: .user, text: "open notes")],
            tier: .vision,
            modelID: model,
            apiKey: "or-test-key",
            customBaseURL: baseURL
        )
        p.openRouterRouting = routing
        return p
    }

    private func chatBody(_ p: LLMRequestPayload) throws -> [String: Any] {
        let url = try XCTUnwrap(CustomOpenAIClient.resolvedEndpointURL(from: p.customBaseURL))
        return CustomOpenAIClient.shared.buildRequestBody(p, endpointURL: url)
    }

    private func provider(_ body: [String: Any]) -> [String: AnyHashable]? {
        (body["provider"] as? [String: Any])?.compactMapValues { $0 as? AnyHashable }
    }

    // MARK: - Per-model decisions

    func testClaudeGetsNoRoutingAtAll() {
        // Even though the lists show ZDR endpoints for Haiku (Vertex, Bedrock): Claude keeps Anthropic's endpoint.
        for privacy in [nil, lists] {
            for model in [OpenRouterCatalog.defaultModel, " Anthropic/Claude-Sonnet-5.5 ", "anthropic/claude-opus-5.5"] {
                XCTAssertEqual(OpenRouterRouting.automatic(modelID: model, privacy: privacy), .off, model)
            }
        }
    }

    func testOpenWeightModelsWithZDREndpointsGetZeroRetention() {
        XCTAssertEqual(
            OpenRouterRouting.automatic(modelID: "z-ai/glm-5.4", privacy: lists),
            OpenRouterRouting(denyDataCollection: true, zeroRetention: true)
        )
        // Closed model with a ZDR endpoint: no zdr, so it keeps its maker's servers.
        XCTAssertEqual(
            OpenRouterRouting.automatic(modelID: "google/gemini-3.8-flash", privacy: lists),
            OpenRouterRouting(denyDataCollection: true)
        )
        // Open weights but no ZDR endpoint that calls tools, or not listed at all: normal routing.
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: "moonshotai/kimi-k3.1-pro", privacy: lists), .off)
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: "openai/gpt-6-luna", privacy: lists), .off)
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: "z-ai/glm-5.4", privacy: nil), .off, "Unknown until the lists load")
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: "  ", privacy: lists), .off)
    }

    func testDeepSeekPickIsPrivateAndFastest() {
        let expected = OpenRouterRouting(denyDataCollection: true, zeroRetention: true, fastestFirst: true)
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: deepSeek, privacy: lists), expected)
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: " DeepSeek/DeepSeek-V4.1-Flash-1214 ", privacy: nil), expected,
                       "Known before the lists load")
        // Once loaded, the live lists win: without a ZDR endpoint it keeps only the speed preference.
        let gone = OpenRouterModelPrivacy(zeroRetentionModelIDs: [], openWeightModelIDs: [deepSeek], fetchedAt: Date())
        XCTAssertEqual(OpenRouterRouting.automatic(modelID: deepSeek, privacy: gone), OpenRouterRouting(fastestFirst: true))

        let pick = OpenRouterCatalog.quickPicks.first { $0.id == deepSeek }
        XCTAssertEqual(pick?.title, "DeepSeek V4.1 Flash (Dec)")
        XCTAssertEqual(OpenRouterCatalog.quickPicks.first?.id, OpenRouterCatalog.defaultModel)
    }

    // MARK: - Request bodies

    func testHaikuBodyOnOpenRouterIsUnchanged() throws {
        let routing = OpenRouterRouting.automatic(modelID: OpenRouterCatalog.defaultModel, privacy: lists)
        let routed = payload(model: OpenRouterCatalog.defaultModel, baseURL: OpenRouterCatalog.baseURL, routing: routing)
        let plain = payload(model: OpenRouterCatalog.defaultModel, baseURL: OpenRouterCatalog.baseURL)
        let body = AnthropicClient.shared.buildRequestBody(routed)
        XCTAssertNil(body["provider"])
        XCTAssertEqual(Set(body.keys), Set(AnthropicClient.shared.buildRequestBody(plain).keys))

        // Byte for byte, as sent.
        func sent(_ p: LLMRequestPayload) throws -> Data {
            let req = try AnthropicClient.shared.makeRequest(
                body: AnthropicClient.shared.buildRequestBody(p),
                apiKey: p.apiKey,
                customBaseURL: p.customBaseURL,
                streaming: true
            )
            return try XCTUnwrap(req.httpBody)
        }
        XCTAssertEqual(try sent(routed), try sent(plain))

        // Even a routing value set by hand never reaches direct Anthropic.
        let forced = OpenRouterRouting(denyDataCollection: true, zeroRetention: true, fastestFirst: true)
        XCTAssertNil(AnthropicClient.shared.buildRequestBody(payload(model: "claude-haiku-5-5", baseURL: nil, routing: forced))["provider"])
    }

    func testChatCompletionsSendsRoutingOnlyToOpenRouter() throws {
        let routing = OpenRouterRouting.automatic(modelID: deepSeek, privacy: lists)
        let on = payload(model: deepSeek, baseURL: OpenRouterCatalog.baseURL, routing: routing)
        let expected: [String: AnyHashable] = ["zdr": true, "data_collection": "deny", "sort": "latency"]
        XCTAssertEqual(provider(try chatBody(on)), expected)

        let url = try XCTUnwrap(CustomOpenAIClient.resolvedEndpointURL(from: OpenRouterCatalog.baseURL))
        for streaming in [false, true] {
            let req = try CustomOpenAIClient.shared.makeURLRequest(payload: on, endpointURL: url, streaming: streaming)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
            XCTAssertEqual(provider(json), expected)
            XCTAssertEqual(json["model"] as? String, deepSeek, "No :nitro suffix; sort does the job")
        }

        for base in ["http://localhost:11434/v1", "https://ai-gateway.vercel.sh/v1", "https://openrouter.ai.example.com/v1"] {
            XCTAssertNil(try chatBody(payload(model: deepSeek, baseURL: base, routing: routing))["provider"], base)
        }
        XCTAssertNil(CustomOpenAIClient.shared.buildRequestBody(on)["provider"], "No endpoint URL, no routing")
        XCTAssertNil(try chatBody(payload(model: deepSeek, baseURL: OpenRouterCatalog.baseURL))["provider"], "Off sends nothing")
    }

    func testEachFieldIsSentOnItsOwn() throws {
        let url = URL(string: "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(OpenRouterRouting(denyDataCollection: true).providerObject(endpointURL: url)?.count, 1)
        XCTAssertEqual(OpenRouterRouting(zeroRetention: true).providerObject(endpointURL: url)?["zdr"] as? Bool, true)
        XCTAssertEqual(OpenRouterRouting(fastestFirst: true).providerObject(endpointURL: url)?["sort"] as? String, "latency")
        XCTAssertNil(OpenRouterRouting.off.providerObject(endpointURL: url))
    }

    func testScreenshotPartsLeaveDetailToTheProvider() throws {
        var p = payload(model: "openai/gpt-6-luna", baseURL: OpenRouterCatalog.baseURL)
        p = LLMRequestPayload(
            systemPrompt: "sys",
            messages: [ConversationMessage(role: .user, text: "click send", imageBase64: "AAAA")],
            tier: .vision,
            modelID: p.modelID,
            apiKey: p.apiKey,
            customBaseURL: p.customBaseURL
        )
        let messages = try XCTUnwrap(try chatBody(p)["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let image = try XCTUnwrap(parts.first { ($0["type"] as? String) == "image_url" }?["image_url"] as? [String: Any])
        XCTAssertNil(image["detail"], "auto already keeps Benson's screenshots at full size")
    }

    // MARK: - Public lists

    func testPrivacyListsParse() throws {
        let zdr = Data("""
        {"data":[
            {"model_id":"deepseek/deepseek-v4.1-flash-1214","supported_parameters":["tools","reasoning"]},
            {"model_id":"vendor/no-tools","supported_parameters":["temperature"]},
            {"model_id":"Z-AI/GLM-5.4","supported_parameters":["tools"]},
            {"provider_name":"no model"}
        ]}
        """.utf8)
        XCTAssertEqual(try OpenRouterModelPrivacy.zeroRetentionModelIDs(fromZDRList: zdr), ["deepseek/deepseek-v4.1-flash-1214", "z-ai/glm-5.4"])

        let models = Data("""
        {"data":[
            {"id":"deepseek/deepseek-v4.1-flash-1214","is_open_weight":true},
            {"id":"anthropic/claude-haiku-5.5","is_open_weight":false},
            {"id":"vendor/unknown"}
        ]}
        """.utf8)
        XCTAssertEqual(try OpenRouterModelPrivacy.openWeightModelIDs(fromModelList: models), ["deepseek/deepseek-v4.1-flash-1214"])
    }

    func testStoreRefreshesInTheBackgroundAndKeepsTheLastGoodCopy() async throws {
        let suite = "benson.tests.openrouter-privacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OpenRouterPrivacyStore(defaults: defaults) { [lists] in lists }
        XCTAssertNil(store.privacy)
        XCTAssertEqual(store.routing(forModel: "z-ai/glm-5.4"), .off)
        await store.refreshIfStale()?.value
        XCTAssertEqual(store.privacy?.zeroRetentionModelIDs, lists.zeroRetentionModelIDs)
        XCTAssertEqual(store.routing(forModel: "z-ai/glm-5.4"), OpenRouterRouting(denyDataCollection: true, zeroRetention: true))
        XCTAssertNil(store.refreshIfStale(), "Fresh lists: no fetch")

        // A later launch starts from the saved copy, and a failed fetch keeps it.
        let failing = OpenRouterPrivacyStore(defaults: defaults) { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(failing.privacy?.openWeightModelIDs, lists.openWeightModelIDs)
        await failing.refreshIfStale(maxAge: 0, now: Date().addingTimeInterval(60))?.value
        XCTAssertEqual(failing.privacy?.zeroRetentionModelIDs, lists.zeroRetentionModelIDs)
    }

    // MARK: - Errors

    func testNoMatchingProviderErrorsGetAClearMessage() {
        let dataPolicy = LLMClientError.httpError(
            404,
            #"{"error":{"message":"No endpoints found matching your data policy (Zero data retention). Configure: https://openrouter.ai/settings/privacy","code":404}}"#
        )
        XCTAssertEqual(LLMErrorClassifier.kind(of: dataPolicy), .noMatchingProvider)
        XCTAssertFalse(LLMRetryPolicy.isTransient(dataPolicy))

        let routing503 = LLMClientError.httpError(503, "There is no available model provider that meets your routing requirements")
        XCTAssertEqual(LLMErrorClassifier.kind(of: routing503), .noMatchingProvider)
        XCTAssertFalse(LLMRetryPolicy.isTransient(routing503), "Retrying cannot help")
        XCTAssertEqual(
            LLMErrorClassifier.kind(of: LLMClientError.serverStreamError(type: "api_error", message: "No allowed providers are available for the selected model.")),
            .noMatchingProvider
        )
        XCTAssertEqual(LLMErrorClassifier.kind(of: LLMClientError.httpError(404, #"{"error":{"message":"model not found"}}"#)), .modelNotFound)
        XCTAssertEqual(LLMErrorClassifier.kind(of: LLMClientError.httpError(503, "overloaded")), .overloaded)

        let zdr = LLMErrorClassifier.present(dataPolicy, provider: "OpenRouter", openRouterRouting: OpenRouterRouting(denyDataCollection: true, zeroRetention: true))
        XCTAssertEqual(zdr.kind, .noMatchingProvider)
        XCTAssertEqual(zdr.action, .openSettings)
        XCTAssertTrue(zdr.message.contains("keeps no data"), zdr.message)
        let deny = LLMErrorClassifier.present(dataPolicy, provider: "OpenRouter", openRouterRouting: OpenRouterRouting(denyDataCollection: true))
        XCTAssertTrue(deny.message.contains("training"), deny.message)
        let account = LLMErrorClassifier.present(dataPolicy, provider: "OpenRouter")
        XCTAssertTrue(account.message.contains("privacy settings"), account.message)

        let friendly = ErrorPresenter.present(classification: zdr, provider: .openRouter)
        XCTAssertEqual(friendly.kind, .modelUnavailable)
        XCTAssertEqual(friendly.pillLabel, "No provider")
        XCTAssertEqual(friendly.action, .openSettings)
        XCTAssertEqual(friendly.message, zdr.message)

        let raw = ErrorPresenter.present(
            rawReply: "API error: API HTTP 404: {\"error\":{\"message\":\"No endpoints found matching your data policy\"}}",
            provider: .openRouter,
            openRouterRouting: OpenRouterRouting(denyDataCollection: true, zeroRetention: true)
        )
        XCTAssertEqual(raw?.pillLabel, "No provider")
        XCTAssertNotEqual(ErrorPresenter.present(rawReply: "API error: API HTTP 404: model_not_found", provider: .openRouter)?.pillLabel, "No provider")

        for text in [zdr.message, deny.message, account.message] {
            XCTAssertFalse(text.contains("\u{2014}"), "No em dashes in UI text")
        }
    }
}
