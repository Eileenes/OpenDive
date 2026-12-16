// UI/SettingsView.swift
// 原生设置面板：BYOK 模型 API Key 配置、权限检测与端侧隐私排除列表、原生 MCP 接入配置一键复制

import SwiftUI
import AppKit

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: OpenDiveCoordinator
    @ObservedObject private var helperManager = HelperAgentManager.shared

    @State private var newBundleID: String = ""
    @State private var copiedHint: String? = nil

    private var executablePath: String {
        Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "/path/to/OpenDive"
    }

    private var mcpJSONSnippet: String {
        """
        {
          "mcpServers": {
            "opendive": {
              "command": "\(executablePath)",
              "args": ["--mcp"]
            }
          }
        }
        """
    }

    private var claudeCodeCommand: String {
        "claude mcp add --scope user opendive -- \"\(executablePath)\" --mcp"
    }

    private var codexCommand: String {
        "codex mcp add opendive -- \"\(executablePath)\" --mcp"
    }

    var body: some View {
        TabView {
            // 标签 1：BYOK 模型接口配置
            Form {
                Section("模型接入协议（BYOK，随时填 Key 即启用）") {
                    Picker("协议类型", selection: Binding(
                        get: { settings.config.providerKind },
                        set: { settings.applyProviderPreset($0) }
                    )) {
                        ForEach(ModelProviderKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }

                    TextField("API Base URL", text: $settings.config.baseURL)
                        .textFieldStyle(.roundedBorder)

                    TextField("模型名称（如 gpt-4o / gemini-2.5-flash / claude-sonnet-4）", text: $settings.config.modelName)
                        .textFieldStyle(.roundedBorder)

                    TextField("全双工实时语音模型（Realtime / Gemini Live）", text: $settings.config.realtimeVoiceModel)
                        .textFieldStyle(.roundedBorder)

                    SecureField("API Key（本地 0600 权限文件保存，也可通过 OPENDIVE_API_KEY 注入）", text: $settings.apiKey)
                        .textFieldStyle(.roundedBorder)
                }

                Section("实时流、安全审批与接管参数") {
                    Stepper("画面流目标帧率：\(settings.config.captureFPS) FPS", value: $settings.config.captureFPS, in: 1...15)
                    Stepper("最大编码宽度：\(settings.config.captureMaxWidth) px", value: $settings.config.captureMaxWidth, in: 800...2560, step: 160)
                    Stepper("物理鼠标接管阈值：\(Int(settings.config.takeoverThresholdPx)) px", value: $settings.config.takeoverThresholdPx, in: 8...80, step: 4)
                    Toggle("显示独立 Agent 虚拟光标", isOn: $settings.config.showAgentCursor)
                    Toggle("启用后台增量 AX 树 Diff 感知", isOn: $settings.config.enableAXDiff)
                    Toggle("标注随目标窗口拖动实时跟随", isOn: $settings.config.enableWindowFollowing)
                    Toggle("开启高危动作范围绑定审批弹窗（删除/发送/危险命令）", isOn: $settings.config.enableApprovalGate)
                    Toggle("语音模式开启人声插话打断（Barge-in）", isOn: $settings.config.enableVoiceBargeIn)
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("模型与参数", systemImage: "cpu")
            }

            // 标签 2：macOS 权限与隐私排除名单
            Form {
                Section("系统权限状态（无需 Full Disk Access）") {
                    HStack {
                        Label("辅助功能（Accessibility）", systemImage: AXPerceptionEngine.hasPermission() ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(AXPerceptionEngine.hasPermission() ? .green : .orange)
                        Spacer()
                        Button("请求授权") {
                            AXPerceptionEngine.requestPermission()
                        }
                    }

                    HStack {
                        Label("屏幕录制（Screen Recording）", systemImage: ScreenCaptureEngine.hasPermission() ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(ScreenCaptureEngine.hasPermission() ? .green : .orange)
                        Spacer()
                        Button("请求授权") {
                            ScreenCaptureEngine.requestPermission()
                        }
                    }

                    HStack {
                        Label("麦克风（实时语音交互）", systemImage: VoiceSessionEngine.hasMicrophonePermission() ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(VoiceSessionEngine.hasMicrophonePermission() ? .green : .orange)
                        Spacer()
                        Button("请求授权") {
                            Task { _ = await VoiceSessionEngine.requestMicrophonePermission() }
                        }
                    }
                }

                Section("独立沙盒常驻热键守护进程（OpenDiveHelper.app）") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("后台常驻热键守护（App Sandbox）")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("当前状态：\(helperManager.statusDescription)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(helperManager.isEnabled ? "停用守护" : "启用守护") {
                            helperManager.setEnabled(!helperManager.isEnabled)
                        }
                        Button("刷新") {
                            helperManager.refreshStatus()
                        }
                    }
                    if let err = helperManager.lastError {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundColor(.orange)
                    }
                }

                Section("端侧隐私排除应用（这些 App 画面不会进入采集流）") {
                    HStack {
                        TextField("输入 Bundle ID（如 com.tencent.xinWeChat）", text: $newBundleID)
                            .textFieldStyle(.roundedBorder)
                        Button("添加") {
                            let b = newBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !b.isEmpty && !settings.config.excludedBundleIDs.contains(b) {
                                settings.config.excludedBundleIDs.append(b)
                                newBundleID = ""
                            }
                        }
                    }

                    ForEach(settings.config.excludedBundleIDs, id: \.self) { bid in
                        HStack {
                            Text(bid)
                                .font(.system(size: 12, design: .monospaced))
                            Spacer()
                            Button(role: .destructive) {
                                settings.config.excludedBundleIDs.removeAll { $0 == bid }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("权限与隐私", systemImage: "lock.shield")
            }

            // 标签 3：原生内置 MCP Server 配置指南
            Form {
                Section("本机 IPC 与原生 MCP 状态") {
                    LabeledContent("IPC Socket 路径", value: settings.ipcSocketPath)
                    LabeledContent("可用 MCP 工具数", value: "9 个（status / capture / ax_tree / execute / annotate / clear_overlay / run_task / stop / history）")
                }

                Section("通用 MCP JSON 配置（Cursor / Antigravity / Claude Desktop）") {
                    Text(mcpJSONSnippet)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.18)))

                    HStack {
                        Button("复制 MCP JSON") {
                            copyToClipboard(mcpJSONSnippet, label: "已复制 MCP JSON")
                        }
                        Button("复制 Claude Code 命令") {
                            copyToClipboard(claudeCodeCommand, label: "已复制 Claude Code 命令")
                        }
                        Button("复制 Codex 命令") {
                            copyToClipboard(codexCommand, label: "已复制 Codex 命令")
                        }
                        if let hint = copiedHint {
                            Text(hint)
                                .font(.system(size: 11))
                                .foregroundColor(.green)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("原生 MCP", systemImage: "point.3.connected.trianglepath.dotted")
            }

            // 标签 4：SQLite 任务历史记录与 Overlay 轨迹视觉回放
            HistoryView(coordinator: coordinator)
                .tabItem {
                    Label("历史与回放", systemImage: "clock.arrow.circlepath")
                }
        }
        .frame(width: 640, height: 470)
    }

    private func copyToClipboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if copiedHint == label { copiedHint = nil }
        }
    }
}
