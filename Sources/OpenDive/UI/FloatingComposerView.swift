// UI/FloatingComposerView.swift
// macOS 原生液态毛玻璃悬浮指令条（Option + Space 随叫随到）：
// 支持文字下达任务、实时流指示灯、一键零 Key 闭环演示、急停、日志展开与 BYOK 设置入口

import SwiftUI
import AppKit

/// 悬浮指令条主界面
struct FloatingComposerView: View {
    @ObservedObject var coordinator: OpenDiveCoordinator
    @ObservedObject var captureEngine: ScreenCaptureEngine
    @ObservedObject var voiceEngine: VoiceSessionEngine
    @ObservedObject var settings: AppSettings

    let onOpenSettings: () -> Void
    let onHide: () -> Void

    @State private var inputText: String = ""
    @State private var showLogs: Bool = false

    private var statusColor: Color {
        switch coordinator.state {
        case .idle: return Color(hex: "#10B981")
        case .capturing, .thinking: return Color(hex: "#38BDF8")
        case .awaitingApproval: return Color(hex: "#F59E0B")
        case .executing: return Color(hex: "#22D3EE")
        case .interrupted: return Color(hex: "#F59E0B")
        case .error: return Color(hex: "#EF4444")
        }
    }

    private var statusLabel: String {
        switch coordinator.state {
        case .idle: return "待命"
        case .capturing: return "感知中"
        case .thinking: return "思考中"
        case .awaitingApproval: return "等待高危审批"
        case .executing: return "执行中 · 动鼠标秒接管"
        case .interrupted: return "已由用户接管"
        case .error: return "执行异常"
        }
    }

    private var isBusy: Bool {
        coordinator.state == .capturing || coordinator.state == .thinking || coordinator.state == .executing || coordinator.state == .awaitingApproval
    }

    private var isVoiceOn: Bool {
        voiceEngine.voiceState != .off && voiceEngine.voiceState != .error
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部状态与快捷工具栏
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: statusColor.opacity(0.8), radius: 4)
                    Text("OpenDive")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                    Text(statusLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }

                Spacer()

                // 实时画面流状态胶囊
                Button(action: toggleStream) {
                    HStack(spacing: 4) {
                        Image(systemName: captureEngine.isStreaming ? "video.fill" : "video.slash")
                            .font(.system(size: 10.5))
                        Text(captureEngine.isStreaming ? "流 #\(captureEngine.latestFrameID)" : "启动流")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(captureEngine.isStreaming ? Color(hex: "#22D3EE") : .white.opacity(0.7))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("开关 ScreenCaptureKit 实时画面捕获流")

                // 全双工实时语音开关 + 动态电平指示
                Button(action: { coordinator.toggleVoiceMode() }) {
                    HStack(spacing: 4) {
                        Image(systemName: isVoiceOn ? "waveform.circle.fill" : "mic.fill")
                            .font(.system(size: 11))
                        Text(voiceButtonTitle)
                            .font(.system(size: 11, weight: .medium))
                        if isVoiceOn {
                            Capsule()
                                .fill(Color(hex: "#34D399"))
                                .frame(width: max(4, CGFloat(voiceEngine.audioLevel) * 24), height: 4)
                                .animation(.linear(duration: 0.08), value: voiceEngine.audioLevel)
                        }
                    }
                    .foregroundColor(isVoiceOn ? Color(hex: "#34D399") : .white.opacity(0.75))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(isVoiceOn ? Color(hex: "#10B981").opacity(0.24) : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("开关全双工实时语音流（未填 Key 时自动启用本地麦克风 VAD 监听与人声打断）")

                // 零 API Key 原生闭环演示按钮
                Button(action: { coordinator.runInteractiveDemo() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5))
                        Text("闭环演示")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(Color(hex: "#C4B5FD"))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color(hex: "#6D28D9").opacity(0.28)))
                }
                .buttonStyle(.plain)
                .help("无需 API Key，直接测试透明 Overlay 标注、窗口跟随、虚拟光标与物理鼠标毫秒接管")

                // 高危审批门安全自检按钮
                Button(action: { coordinator.runApprovalGateSelfTest() }) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(hex: "#FBBF24"))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color(hex: "#F59E0B").opacity(0.16)))
                }
                .buttonStyle(.plain)
                .help("体验高危动作范围绑定审批弹窗（仅安全模拟，不执行真实命令）")

                // 清空屏幕标注
                Button(action: { coordinator.overlayManager.clearAll() }) {
                    Image(systemName: "eraser")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.72))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("清空屏幕上的所有标注")

                // 日志开关
                Button(action: { withAnimation(.easeInOut(duration: 0.18)) { showLogs.toggle() } }) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 12))
                        .foregroundColor(showLogs ? Color(hex: "#22D3EE") : .white.opacity(0.72))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("展开/收起实时运行日志")

                // 打开 BYOK 与 MCP 设置
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12))
                        .foregroundColor(settings.hasAPIKey ? .white.opacity(0.8) : Color(hex: "#F59E0B"))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("打开模型 API Key、隐私排除与 MCP 接入设置")

                Button(action: onHide) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.55))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("隐藏悬浮条（Option + Space 随时呼出）")
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 8)

            // 核心文字任务输入框
            HStack(spacing: 10) {
                TextField(
                    settings.hasAPIKey
                        ? "输入桌面任务（回车开始，动鼠标或双击 Esc 随时接管）…"
                        : "输入任务（可先点「闭环演示」体验，或点右上角齿轮填入 API Key）…",
                    text: $inputText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundColor(.white)
                .onSubmit {
                    submitInput()
                }

                if isBusy {
                    Button(action: { coordinator.stopAndReset(reason: "用户点击急停") }) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10))
                            Text("急停")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color(hex: "#EF4444")))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: submitInput) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 24))
                            .foregroundColor(inputText.trimmingCharacters(in: .whitespaces).isEmpty ? .white.opacity(0.25) : Color(hex: "#22D3EE"))
                    }
                    .buttonStyle(.plain)
                    .disabled(inputText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            // 实时语音字幕条（开启语音后自动呈现）
            if isVoiceOn || voiceEngine.lastError != nil {
                HStack(spacing: 8) {
                    Image(systemName: isVoiceOn ? "waveform" : "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(isVoiceOn ? Color(hex: "#34D399") : Color(hex: "#FCA5A5"))
                    Text(voiceEngine.lastError ?? voiceEngine.liveTranscript)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.88))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            // 底部精简状态条（权限 + 模型 + MCP 就绪状态）
            HStack(spacing: 12) {
                Label(
                    AXPerceptionEngine.hasPermission() ? "辅助功能已就绪" : "待授辅助功能",
                    systemImage: AXPerceptionEngine.hasPermission() ? "checkmark.shield.fill" : "exclamationmark.triangle.fill"
                )
                .foregroundColor(AXPerceptionEngine.hasPermission() ? Color(hex: "#34D399") : Color(hex: "#F59E0B"))

                Label(
                    ScreenCaptureEngine.hasPermission() ? "录屏已就绪" : "待授屏幕录制",
                    systemImage: ScreenCaptureEngine.hasPermission() ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .foregroundColor(ScreenCaptureEngine.hasPermission() ? Color(hex: "#34D399") : Color(hex: "#F59E0B"))

                Spacer()

                Text("MCP IPC 已监听 · ⌥Space 呼出")
                    .foregroundColor(.white.opacity(0.5))
            }
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.bottom, showLogs ? 8 : 11)

            // 可折叠实时执行日志抽屉
            if showLogs {
                Divider().background(Color.white.opacity(0.12))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(coordinator.logs) { entry in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(formatTime(entry.timestamp))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.4))
                                    Text(entry.message)
                                        .font(.system(size: 11))
                                        .foregroundColor(logColor(entry.level))
                                        .textSelection(.enabled)
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: 145)
                    .onChange(of: coordinator.logs.count) { _, _ in
                        if let last = coordinator.logs.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .frame(width: 640)
        .background(
            VisualEffectBlurView(material: .hudWindow, blendingMode: .behindWindow)
                .overlay(Color(hex: "#0B1120").opacity(0.72))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.24), Color(hex: "#22D3EE").opacity(0.32)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
    }

    private var voiceButtonTitle: String {
        switch voiceEngine.voiceState {
        case .connecting: return "连接中"
        case .listening: return "收音中"
        case .speaking: return "播报中"
        case .localMonitor: return "本地VAD"
        case .off, .error: return "语音"
        }
    }

    private func submitInput() {
        let cmd = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        inputText = ""
        coordinator.runNaturalLanguageTask(cmd)
    }

    private func toggleStream() {
        Task {
            if captureEngine.isStreaming {
                await coordinator.stopStreaming()
            } else {
                try? await coordinator.ensureStreamingStarted()
            }
        }
    }

    private func formatTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    private func logColor(_ level: String) -> Color {
        switch level {
        case "action": return Color(hex: "#67E8F9")
        case "interrupt": return Color(hex: "#FBBF24")
        case "warn": return Color(hex: "#FCD34D")
        case "error": return Color(hex: "#FCA5A5")
        default: return .white.opacity(0.82)
        }
    }
}

/// 包装 NSVisualEffectView 实现 macOS 原生背景毛玻璃模糊
struct VisualEffectBlurView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
