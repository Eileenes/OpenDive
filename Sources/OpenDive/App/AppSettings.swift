// App/AppSettings.swift
// 管理 BYOK 模型配置、隐私排除应用列表、采集参数与 API Key 存储

import Foundation
import Combine

/// 支持的云端/本地模型厂商协议类型
enum ModelProviderKind: String, CaseIterable, Codable, Identifiable {
    case openAICompatible = "openai_compatible" // OpenAI / OpenRouter / DeepSeek / Qwen / 本地 Ollama 等兼容接口
    case gemini = "gemini"                      // Google Gemini 原生 REST 接口
    case anthropic = "anthropic"                // Anthropic Claude Messages 接口

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI / 兼容协议"
        case .gemini: return "Google Gemini"
        case .anthropic: return "Anthropic Claude"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAICompatible: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .anthropic: return "https://api.anthropic.com/v1"
        }
    }

    var defaultModelName: String {
        switch self {
        case .openAICompatible: return "gpt-4o"
        case .gemini: return "gemini-2.5-flash"
        case .anthropic: return "claude-sonnet-4-20250514"
        }
    }
}

/// 持久化配置模型（保存在本机 UserDefaults，API Key 单独安全存储于 0600 权限文件）
struct PersistedSettings: Codable {
    var providerKind: ModelProviderKind = .openAICompatible
    var baseURL: String = ModelProviderKind.openAICompatible.defaultBaseURL
    var modelName: String = ModelProviderKind.openAICompatible.defaultModelName
    var captureFPS: Int = 4                      // 实时流目标帧率（1 ~ 15 FPS）
    var captureMaxWidth: Int = 1440              // 编码推给模型时的最大宽度
    var jpegQuality: Double = 0.72               // JPEG 压缩质量
    var maxStepsPerTask: Int = 12                // 单次任务最大循环步数上限
    var takeoverThresholdPx: Double = 22.0       // 物理鼠标移动超过多少像素即判定人工接管
    var showAgentCursor: Bool = true             // 是否显示独立的 Agent 虚拟光标
    var enableAXDiff: Bool = true                // 是否开启增量 AX 树辅助感知
    var enableApprovalGate: Bool = true          // 是否开启高危动作审批弹窗（删文件/发消息/危险终端命令）
    var enableWindowFollowing: Bool = true       // 是否让 Overlay 标注随目标窗口拖动实时跟随
    var enableVoiceBargeIn: Bool = true          // 语音模式下人声插话是否立即打断 AI 播报并纠偏
    var realtimeVoiceModel: String = "gpt-4o-realtime-preview" // 全双工语音实时流模型名（Gemini 模式自动适配 Live 模型）
    var excludedBundleIDs: [String] = [          // 默认端侧隐私排除应用（画面不进入采集流）
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.apple.keychainaccess"
    ]
}

/// 全局可观测设置管理器
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var config: PersistedSettings {
        didSet { saveConfig() }
    }

    @Published var apiKey: String {
        didSet { saveAPIKey(apiKey) }
    }

    private let configDirURL: URL
    private let configFileURL: URL
    private let secretFileURL: URL

    /// 是否有可用的 API Key
    var hasAPIKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 本机 IPC Socket 路径（放在 ~/.opendive/ipc.sock，保证路径短于 104 字节）
    var ipcSocketPath: String {
        configDirURL.appendingPathComponent("ipc.sock").path
    }

    /// 截图临时缓存目录
    var framesCacheDir: URL {
        let dir = configDirURL.appendingPathComponent("frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDirURL = home.appendingPathComponent(".opendive", isDirectory: true)
        self.configFileURL = configDirURL.appendingPathComponent("config.json")
        self.secretFileURL = configDirURL.appendingPathComponent("secrets.json")

        // 确保目录存在且仅当前用户可读写（0700）
        try? FileManager.default.createDirectory(
            at: configDirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        if let data = try? Data(contentsOf: configFileURL),
           let decoded = try? JSONDecoder().decode(PersistedSettings.self, from: data) {
            self.config = decoded
        } else {
            self.config = PersistedSettings()
        }

        // 读取本机密钥文件，也支持通过环境变量 OPENDIVE_API_KEY 覆盖
        if let envKey = ProcessInfo.processInfo.environment["OPENDIVE_API_KEY"], !envKey.isEmpty {
            self.apiKey = envKey
        } else if let secretData = try? Data(contentsOf: secretFileURL),
                  let dict = try? JSONDecoder().decode([String: String].self, from: secretData),
                  let savedKey = dict["apiKey"] {
            self.apiKey = savedKey
        } else {
            self.apiKey = ""
        }
    }

    /// SQLite 历史任务与检查点数据库路径
    var historyDatabasePath: String {
        configDirURL.appendingPathComponent("history.sqlite").path
    }

    /// 切换厂商预设时自动填充默认地址与模型名
    func applyProviderPreset(_ kind: ModelProviderKind) {
        config.providerKind = kind
        config.baseURL = kind.defaultBaseURL
        config.modelName = kind.defaultModelName
        switch kind {
        case .openAICompatible:
            config.realtimeVoiceModel = "gpt-4o-realtime-preview"
        case .gemini:
            config.realtimeVoiceModel = "gemini-2.5-flash-native-audio-preview-09-2025"
        case .anthropic:
            config.realtimeVoiceModel = "local-vad"
        }
    }

    private func saveConfig() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
    }

    private func saveAPIKey(_ key: String) {
        let payload = ["apiKey": key]
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: secretFileURL, options: .atomic)
            // 严格限制权限为 0600，仅本人可读
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretFileURL.path)
        }
    }
}
