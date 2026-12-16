// Core/ModelProvider.swift
// 模型无关的大脑抽象层：支持填入 API Key 后即插即用对接 OpenAI 兼容 / Gemini / Anthropic

import Foundation

/// 大脑模型调用错误定义
enum ModelProviderError: LocalizedError {
    case missingAPIKey
    case invalidEndpoint(String)
    case httpError(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置 API Key，请先在设置中填写或使用「本地演示」/ MCP 模式。"
        case .invalidEndpoint(let url):
            return "无效的 API 地址：\(url)"
        case .httpError(let code, let body):
            return "模型接口返回错误 HTTP \(code)：\(body.prefix(300))"
        case .invalidResponse(let detail):
            return "无法解析模型动作响应：\(detail)"
        }
    }
}

/// 传给视觉决策模型的上下文包
struct TurnContext {
    var task: String
    var stepIndex: Int
    var frame: CapturedFrame?
    var axSnapshot: AXPerceptionSnapshot?
    var recentActionLogs: [String]
}

/// 模型决策引擎统一协议（未来接 LiveKit/WebRTC 全双工流只需新增实现类）
protocol ModelProviderProtocol {
    func decideNextTurn(context: TurnContext, settings: PersistedSettings, apiKey: String) async throws -> AgentTurnResponse
}

/// 通用 BYOK 多厂商视觉决策路由器
final class BYOKModelProvider: ModelProviderProtocol {
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)
    }

    func decideNextTurn(context: TurnContext, settings: PersistedSettings, apiKey: String) async throws -> AgentTurnResponse {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw ModelProviderError.missingAPIKey
        }

        let systemPrompt = buildSystemPrompt()
        let userPrompt = buildUserPrompt(context: context)

        let rawText: String
        switch settings.providerKind {
        case .openAICompatible:
            rawText = try await callOpenAICompatible(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: context.frame?.jpegBase64,
                settings: settings,
                apiKey: trimmedKey
            )
        case .gemini:
            rawText = try await callGemini(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: context.frame?.jpegBase64,
                settings: settings,
                apiKey: trimmedKey
            )
        case .anthropic:
            rawText = try await callAnthropic(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: context.frame?.jpegBase64,
                settings: settings,
                apiKey: trimmedKey
            )
        }

        return try parseAgentTurnResponse(from: rawText)
    }

    /// 构造系统提示词：约定严格 JSON 动作批次与归一化坐标系
    private func buildSystemPrompt() -> String {
        """
        你是运行在 macOS 上的实时桌面操作助手 OpenDive。
        你会收到当前主屏画面截图以及前台应用的紧凑无障碍（AX）控件增量摘要。
        所有坐标必须使用归一化坐标 [0.0, 1.0]，原点 (0, 0) 在屏幕左上角，(1, 1) 在屏幕右下角。
        你可以一次返回 1~4 个连续确定的动作（Action Chunking）以减少延迟，并在关键操作前穿插 annotate 在屏幕上画框或箭头提示用户。
        严禁操作密码输入框；如遇删除、发送消息、支付等高危步骤请停止并说明。

        你必须且仅返回合法的 JSON 对象，结构如下：
        {
          "thought": "简短中文分析",
          "done": false,
          "summary": "当 done 为 true 时给出的完成总结，否则为 null",
          "actions": [
            {
              "type": "annotate | move | click | double_click | right_click | drag | scroll | type_text | key_combo | wait | clear_overlay | finish",
              "x": 0.5,
              "y": 0.5,
              "toX": null,
              "toY": null,
              "width": null,
              "height": null,
              "deltaX": null,
              "deltaY": null,
              "text": null,
              "keys": null,
              "durationMs": 220,
              "shape": "box | circle | arrow | label | ripple",
              "colorHex": "#22D3EE",
              "ttlSeconds": 3.5,
              "label": "给用户看的短提示"
            }
          ]
        }
        """
    }

    private func buildUserPrompt(context: TurnContext) -> String {
        var lines: [String] = []
        lines.append("用户任务：\(context.task)")
        lines.append("当前轮次：第 \(context.stepIndex + 1) 步")
        if let frame = context.frame {
            lines.append("当前屏幕分辨率：逻辑 \(Int(frame.logicalWidth))x\(Int(frame.logicalHeight))（缩放 \(frame.scaleFactor)x），画面变化度 \(String(format: "%.3f", frame.changeScore))")
        }
        if let ax = context.axSnapshot {
            lines.append("前台应用：\(ax.frontmostAppName)（\(ax.frontmostBundleID)），安全密码焦点：\(ax.hasSecureInputFocus)")
            if !ax.diffText.isEmpty {
                lines.append("AX 增量变化：\n\(ax.diffText)")
            } else if !ax.compactText.isEmpty {
                lines.append("AX 控件摘要：\n\(ax.compactText)")
            }
        }
        if !context.recentActionLogs.isEmpty {
            lines.append("已执行记录：\n" + context.recentActionLogs.suffix(8).joined(separator: "\n"))
        }
        lines.append("请返回下一步 JSON 指令。")
        return lines.joined(separator: "\n\n")
    }

    /// 调用 OpenAI 及兼容接口（/chat/completions）
    private func callOpenAICompatible(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        settings: PersistedSettings,
        apiKey: String
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/chat/completions") else {
            throw ModelProviderError.invalidEndpoint(base)
        }

        var userContent: [[String: Any]] = [
            ["type": "text", "text": userPrompt]
        ]
        if let b64 = jpegBase64 {
            userContent.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(b64)"]
            ])
        }

        let body: [String: Any] = [
            "model": settings.modelName,
            "temperature": 0.1,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelProviderError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ModelProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ModelProviderError.invalidResponse("缺少 choices[0].message.content")
        }
        return content
    }

    /// 调用 Google Gemini 原生接口（generateContent）
    private func callGemini(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        settings: PersistedSettings,
        apiKey: String
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = "\(base)/models/\(settings.modelName):generateContent?key=\(apiKey)"
        guard let url = URL(string: endpoint) else {
            throw ModelProviderError.invalidEndpoint(base)
        }

        var parts: [[String: Any]] = [["text": userPrompt]]
        if let b64 = jpegBase64 {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": b64
                ]
            ])
        }

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": systemPrompt]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelProviderError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ModelProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let respParts = content["parts"] as? [[String: Any]],
              let text = respParts.first?["text"] as? String else {
            throw ModelProviderError.invalidResponse("缺少 candidates[0].content.parts[0].text")
        }
        return text
    }

    /// 调用 Anthropic Claude 原生接口（/messages）
    private func callAnthropic(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        settings: PersistedSettings,
        apiKey: String
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/messages") else {
            throw ModelProviderError.invalidEndpoint(base)
        }

        var blocks: [[String: Any]] = []
        if let b64 = jpegBase64 {
            blocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": b64
                ]
            ])
        }
        blocks.append(["type": "text", "text": userPrompt])

        let body: [String: Any] = [
            "model": settings.modelName,
            "max_tokens": 1024,
            "system": systemPrompt,
            "messages": [
                ["role": "user", "content": blocks]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelProviderError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ModelProviderError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let text = content.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String else {
            throw ModelProviderError.invalidResponse("缺少 content text 块")
        }
        return text
    }

    /// 容错提取模型返回的 JSON（自动剥离 ```json 代码块包裹）
    private func parseAgentTurnResponse(from raw: String) throws -> AgentTurnResponse {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if cleaned.hasSuffix("```") {
                cleaned = String(cleaned.dropLast(3))
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw ModelProviderError.invalidResponse("UTF-8 编码异常")
        }
        do {
            return try JSONDecoder().decode(AgentTurnResponse.self, from: data)
        } catch {
            throw ModelProviderError.invalidResponse("\(error.localizedDescription) | 原始文本：\(cleaned.prefix(200))")
        }
    }
}
