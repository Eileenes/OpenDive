// Voice/VoiceSessionEngine.swift
// 原生全双工实时语音引擎（AVAudioEngine + 端侧 VAD/插话打断 Barge-in + 双向 WebSocket）：
// 1. 已填 OpenAI API Key：直连 OpenAI Realtime API（24kHz PCM16 全双工音频 + 实时工具调用）
// 2. 已填 Gemini API Key：直连 Gemini Live BidiGenerateContent（16kHz 音频 + 画面帧流 + 24kHz 语音回复 + 工具调用）
// 3. 未填 Key：自动切换「本地麦克风 VAD 监听模式」，可即时验收麦克风波形、人声打断与语音播报反馈

import Foundation
import AppKit
@preconcurrency import AVFoundation

/// 全双工实时语音引擎
@MainActor
final class VoiceSessionEngine: ObservableObject {
    @Published private(set) var voiceState: VoiceSessionState = .off
    @Published private(set) var audioLevel: Double = 0.0         // 归一化音量包络 (0.0 ~ 1.0)
    @Published private(set) var liveTranscript: String = ""      // 最新识别/播报字幕
    @Published private(set) var lastError: String? = nil

    /// 回调：检测到用户人声插话（用于 Barge-in 打断当前 AI 播报或纠偏）
    var onUserSpeechBargeIn: (() -> Void)?
    /// 回调：实时模型下发了桌面动作批次（边说边动）
    var onReceiveRealtimeActions: (([DesktopAction], String?) -> Void)?
    /// 回调：需要按需拉取一帧实时桌面 JPEG 同步喂给多模态 Live 流
    var onRequestCurrentFrameBase64: (() -> String?)?
    /// 回调：向主控记录语音日志
    var onLog: ((String, String) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var playbackFormat: AVAudioFormat?
    private var wsTask: URLSessionWebSocketTask?
    private var wsSession: URLSession?
    private var receiveLoopTask: Task<Void, Never>?
    private var framePushTask: Task<Void, Never>?
    private var activeProviderKind: ModelProviderKind = .openAICompatible

    private let vadLock = NSLock()
    private var consecutiveSpeechFrames: Int = 0
    private var lastBargeInTime: TimeInterval = 0
    private var isPlayerAttached: Bool = false
    private let localSynthesizer = AVSpeechSynthesizer()

    /// 检查麦克风系统授权状态
    static func hasMicrophonePermission() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// 异步请求麦克风系统权限
    static func requestMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// 一键开关实时语音会话
    func toggleVoiceSession(settings: PersistedSettings, apiKey: String) async {
        if voiceState != .off && voiceState != .error {
            stopVoiceSession()
        } else {
            await startVoiceSession(settings: settings, apiKey: apiKey)
        }
    }

    /// 启动全双工语音会话
    func startVoiceSession(settings: PersistedSettings, apiKey: String) async {
        stopVoiceSession()
        lastError = nil

        let granted = await Self.requestMicrophonePermission()
        guard granted else {
            voiceState = .error
            lastError = "未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 OpenDive。"
            onLog?("warn", lastError ?? "")
            return
        }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        activeProviderKind = settings.providerKind

        // 无 Key 或使用 Anthropic（暂无公开 WebSocket 实时语音通道）时，启用本地麦克风 VAD 监听模式
        if trimmedKey.isEmpty || settings.providerKind == .anthropic {
            do {
                try startAudioCapturePipeline(targetSampleRate: 16000, sendToWebSocket: false, enableBargeIn: settings.enableVoiceBargeIn)
                voiceState = .localMonitor
                liveTranscript = "本地麦克风 VAD 监听中（填入 OpenAI / Gemini Key 即自动升级全双工实时语音流）"
                onLog?("info", "已开启本地麦克风 VAD 监听模式（检测到人声可触发 Barge-in 打断）")
                playVoiceCue(start: true)
            } catch {
                voiceState = .error
                lastError = "启动麦克风采集失败：\(error.localizedDescription)"
                onLog?("error", lastError ?? "")
            }
            return
        }

        // 有 OpenAI 或 Gemini Key：建立全双工实时 WebSocket 通道
        voiceState = .connecting
        liveTranscript = "正在连接 \(settings.providerKind.displayName) 全双工实时流…"
        do {
            switch settings.providerKind {
            case .openAICompatible:
                try await connectOpenAIRealtime(settings: settings, apiKey: trimmedKey)
                try startAudioCapturePipeline(targetSampleRate: 24000, sendToWebSocket: true, enableBargeIn: settings.enableVoiceBargeIn)
            case .gemini:
                try await connectGeminiLive(settings: settings, apiKey: trimmedKey)
                try startAudioCapturePipeline(targetSampleRate: 16000, sendToWebSocket: true, enableBargeIn: settings.enableVoiceBargeIn)
                startGeminiVideoFrameFeed()
            case .anthropic:
                break
            }
            voiceState = .listening
            liveTranscript = "全双工语音已连接 · 直接说话即可下达指令或随时打断"
            onLog?("info", "全双工实时语音通道已建立（\(settings.realtimeVoiceModel)）")
            playVoiceCue(start: true)
        } catch {
            stopVoiceSession()
            voiceState = .error
            lastError = "实时语音连接失败：\(error.localizedDescription)"
            onLog?("error", lastError ?? "")
        }
    }

    /// 停止全部音频采集、播放与 WebSocket 通道
    func stopVoiceSession() {
        framePushTask?.cancel()
        framePushTask = nil
        receiveLoopTask?.cancel()
        receiveLoopTask = nil

        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil

        audioEngine.inputNode.removeTap(onBus: 0)
        if playerNode.isPlaying {
            playerNode.stop()
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if localSynthesizer.isSpeaking {
            localSynthesizer.stopSpeaking(at: .immediate)
        }

        if voiceState != .off {
            playVoiceCue(start: false)
        }
        voiceState = .off
        audioLevel = 0.0
    }

    /// 在本地播报一句简短中文语音反馈（不干扰实时 WebSocket 播放）
    func speakLocalNotice(_ text: String) {
        guard voiceState == .localMonitor else { return }
        if localSynthesizer.isSpeaking {
            localSynthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        localSynthesizer.speak(utterance)
    }

    /// 立刻中断当前 AI 语音播报（用于用户开口插话 Barge-in）
    func interruptAssistantPlayback() {
        if playerNode.isPlaying {
            playerNode.stop()
            playerNode.play()
        }
        if localSynthesizer.isSpeaking {
            localSynthesizer.stopSpeaking(at: .immediate)
        }
        if voiceState == .speaking {
            voiceState = .listening
        }
        if activeProviderKind == .openAICompatible {
            sendWSJSON(["type": "response.cancel"])
        }
    }

    /// 启动 AVAudioEngine 麦克风采集、硬件回声消除（若支持）、PCM16 转换与播放节点
    private func startAudioCapturePipeline(targetSampleRate: Double, sendToWebSocket: Bool, enableBargeIn: Bool) throws {
        let inputNode = audioEngine.inputNode
        // 尝试开启系统 VoiceProcessing（内建 AEC 回声消除），部分虚拟声卡不支持则静默降级
        try? inputNode.setVoiceProcessingEnabled(true)

        let playFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
        self.playbackFormat = playFmt
        if !isPlayerAttached {
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: playFmt)
            isPlayerAttached = true
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "OpenDiveVoice", code: -1, userInfo: [NSLocalizedDescriptionKey: "未检测到可用的麦克风输入格式"])
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "OpenDiveVoice", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法初始化音频重采样转换器"])
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let rms = Self.computeRMS(buffer: buffer)
            let normalized = min(max(rms * 6.5, 0.0), 1.0)

            // 端侧能量门限 VAD：连续多帧高于阈值即视为用户开口说话
            let triggeredBargeIn: Bool = self.vadLock.withLock {
                if normalized > 0.24 {
                    self.consecutiveSpeechFrames += 1
                    let now = Date().timeIntervalSince1970
                    if enableBargeIn && self.consecutiveSpeechFrames == 4 && (now - self.lastBargeInTime) > 1.2 {
                        self.lastBargeInTime = now
                        return true
                    }
                } else {
                    self.consecutiveSpeechFrames = 0
                }
                return false
            }

            // 重采样为单声道 Int16 PCM 推送给全双工实时接口
            var pcmData: Data? = nil
            if sendToWebSocket {
                pcmData = Self.convertToPCM16(buffer: buffer, converter: converter, targetFormat: targetFormat)
            }

            Task { @MainActor in
                self.audioLevel = normalized
                if triggeredBargeIn {
                    self.interruptAssistantPlayback()
                    self.onUserSpeechBargeIn?()
                }
                if let pcmData, !pcmData.isEmpty {
                    self.pushMicrophonePCM(pcmData)
                }
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        playerNode.play()
    }

    // MARK: - OpenAI Realtime API 全双工 WebSocket

    private func connectOpenAIRealtime(settings: PersistedSettings, apiKey: String) async throws {
        var base = settings.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        base = base.replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        let model = settings.realtimeVoiceModel.isEmpty ? "gpt-4o-realtime-preview" : settings.realtimeVoiceModel
        guard let url = URL(string: "\(base)/realtime?model=\(model)") else {
            throw ModelProviderError.invalidEndpoint(base)
        }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")

        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: req)
        self.wsSession = session
        self.wsTask = task
        task.resume()

        // 下发 session.update：启用服务端 VAD、PCM16 音流与桌面控制工具声明
        let sessionUpdate: [String: Any] = [
            "type": "session.update",
            "session": [
                "modalities": ["audio", "text"],
                "instructions": "你是 OpenDive 实时桌面语音助手。简明中文回复，用户要求操作桌面或标注屏幕时立即调用 execute_actions 工具，所有坐标使用归一化 [0, 1]。",
                "input_audio_format": "pcm16",
                "output_audio_format": "pcm16",
                "turn_detection": ["type": "server_vad"],
                "tools": realtimeToolSchemasForOpenAI()
            ]
        ]
        sendWSJSON(sessionUpdate)
        startReceiveLoop()
    }

    // MARK: - Google Gemini Live API 全双工音视频 WebSocket

    private func connectGeminiLive(settings: PersistedSettings, apiKey: String) async throws {
        let model = settings.realtimeVoiceModel.isEmpty ? "gemini-2.5-flash-native-audio-preview-09-2025" : settings.realtimeVoiceModel
        let urlStr = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(apiKey)"
        guard let url = URL(string: urlStr) else {
            throw ModelProviderError.invalidEndpoint(urlStr)
        }

        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.wsSession = session
        self.wsTask = task
        task.resume()

        // 发送 Gemini Live setup 握手包（开启 AUDIO 响应与实时桌面动作函数调用）
        let setupMsg: [String: Any] = [
            "setup": [
                "model": "models/\(model)",
                "generationConfig": [
                    "responseModalities": ["AUDIO"]
                ],
                "systemInstruction": [
                    "parts": [
                        ["text": "你是 OpenDive 实时 macOS 桌面助手，你会持续看到用户桌面视频流并听到用户语音。需要点击、输入或画框指引时立即调用 execute_actions，坐标采用归一化 [0, 1]。"]
                    ]
                ],
                "tools": [
                    ["functionDeclarations": realtimeToolSchemasForGemini()]
                ]
            ]
        ]
        sendWSJSON(setupMsg)
        startReceiveLoop()
    }

    /// 在 Gemini Live 模式下按 1 FPS 向同一 WebSocket 交错推送实时桌面帧，实现“边看边听边动”
    private func startGeminiVideoFrameFeed() {
        framePushTask?.cancel()
        framePushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.voiceState == .listening || self.voiceState == .speaking else { continue }
                if let b64 = self.onRequestCurrentFrameBase64?(), !b64.isEmpty {
                    self.sendWSJSON([
                        "realtimeInput": [
                            "mediaChunks": [
                                ["mimeType": "image/jpeg", "data": b64]
                            ]
                        ]
                    ])
                }
            }
        }
    }

    /// 将实时麦克风 PCM16 切片推入已连接的实时 WebSocket
    private func pushMicrophonePCM(_ data: Data) {
        let b64 = data.base64EncodedString()
        switch activeProviderKind {
        case .openAICompatible:
            sendWSJSON(["type": "input_audio_buffer.append", "audio": b64])
        case .gemini:
            sendWSJSON([
                "realtimeInput": [
                    "mediaChunks": [
                        ["mimeType": "audio/pcm;rate=16000", "data": b64]
                    ]
                ]
            ])
        case .anthropic:
            break
        }
    }

    private func startReceiveLoop() {
        receiveLoopTask?.cancel()
        receiveLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let task = self.wsTask else { break }
                do {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        self.handleIncomingWSText(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleIncomingWSText(text)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    if !Task.isCancelled {
                        self.voiceState = .error
                        self.lastError = "实时语音连接已断开：\(error.localizedDescription)"
                        self.onLog?("warn", self.lastError ?? "")
                    }
                    break
                }
            }
        }
    }

    /// 解析 OpenAI Realtime / Gemini Live 下行的语音音频块、实时字幕与工具调用指令
    private func handleIncomingWSText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        // OpenAI Realtime 事件处理
        if let type = json["type"] as? String {
            switch type {
            case "response.audio.delta":
                if let b64 = json["delta"] as? String, let pcm = Data(base64Encoded: b64) {
                    voiceState = .speaking
                    enqueuePCM16Playback(pcm)
                }
            case "response.audio_transcript.delta":
                if let delta = json["delta"] as? String {
                    liveTranscript += delta
                }
            case "response.audio_transcript.done":
                if let full = json["transcript"] as? String {
                    liveTranscript = full
                    onLog?("info", "语音回复：\(full)")
                }
            case "response.done":
                if voiceState == .speaking { voiceState = .listening }
            case "response.function_call_arguments.done":
                if let argsStr = json["arguments"] as? String,
                   let callID = json["call_id"] as? String {
                    dispatchRealtimeActionsJSON(argsStr, note: "Realtime 语音指令")
                    sendWSJSON([
                        "type": "conversation.item.create",
                        "item": [
                            "type": "function_call_output",
                            "call_id": callID,
                            "output": "{\"ok\":true}"
                        ]
                    ])
                    sendWSJSON(["type": "response.create"])
                }
            case "error":
                if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                    lastError = msg
                    onLog?("error", "Realtime 错误：\(msg)")
                }
            default:
                break
            }
            return
        }

        // Gemini Live 下行消息处理
        if let serverContent = json["serverContent"] as? [String: Any],
           let modelTurn = serverContent["modelTurn"] as? [String: Any],
           let parts = modelTurn["parts"] as? [[String: Any]] {
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any],
                   let mime = inline["mimeType"] as? String,
                   mime.hasPrefix("audio/pcm"),
                   let b64 = inline["data"] as? String,
                   let pcm = Data(base64Encoded: b64) {
                    voiceState = .speaking
                    enqueuePCM16Playback(pcm)
                }
                if let txt = part["text"] as? String, !txt.isEmpty {
                    liveTranscript = txt
                }
            }
            if (serverContent["turnComplete"] as? Bool) == true, voiceState == .speaking {
                voiceState = .listening
            }
        }

        if let toolCall = json["toolCall"] as? [String: Any],
           let funcCalls = toolCall["functionCalls"] as? [[String: Any]] {
            var responses: [[String: Any]] = []
            for fc in funcCalls {
                let name = fc["name"] as? String ?? ""
                let id = fc["id"] as? String ?? UUID().uuidString
                if name == "execute_actions",
                   let args = fc["args"],
                   let argData = try? JSONSerialization.data(withJSONObject: args),
                   let argStr = String(data: argData, encoding: .utf8) {
                    dispatchRealtimeActionsJSON(argStr, note: "Gemini Live 语音指令")
                }
                responses.append([
                    "id": id,
                    "name": name,
                    "response": ["result": ["ok": true]]
                ])
            }
            sendWSJSON(["toolResponse": ["functionResponses": responses]])
        }
    }

    private func dispatchRealtimeActionsJSON(_ argsJSON: String, note: String) {
        guard let data = argsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawActions = dict["actions"],
              let actData = try? JSONSerialization.data(withJSONObject: rawActions),
              let actions = try? JSONDecoder().decode([DesktopAction].self, from: actData) else {
            return
        }
        onReceiveRealtimeActions?(actions, note)
    }

    /// 将 24kHz 单声道 Int16 PCM 音频块低延迟送入 AVAudioPlayerNode 播放
    private func enqueuePCM16Playback(_ pcmData: Data) {
        guard let fmt = playbackFormat else { return }
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcmData.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                dst[i] = Float(src[i]) / 32768.0
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(buffer)
    }

    private func sendWSJSON(_ dict: [String: Any]) {
        guard let task = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(text)) { _ in }
    }

    private func playVoiceCue(start: Bool) {
        let name = start ? NSSound.Name("Tink") : NSSound.Name("Pop")
        NSSound(named: name)?.play()
    }

    private func realtimeToolSchemasForOpenAI() -> [[String: Any]] {
        [
            [
                "type": "function",
                "name": "execute_actions",
                "description": "在 macOS 桌面上执行一批动作或绘制屏幕引导标注，坐标归一化到 [0.0, 1.0]。",
                "parameters": [
                    "type": "object",
                    "required": ["actions"],
                    "properties": [
                        "actions": [
                            "type": "array",
                            "items": ["type": "object"]
                        ]
                    ]
                ]
            ]
        ]
    }

    private func realtimeToolSchemasForGemini() -> [[String: Any]] {
        [
            [
                "name": "execute_actions",
                "description": "在 macOS 桌面上执行动作（move/click/type_text/key_combo/annotate 等），坐标归一化到 [0.0, 1.0]。",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "actions": [
                            "type": "ARRAY",
                            "items": ["type": "OBJECT"]
                        ]
                    ],
                    "required": ["actions"]
                ]
            ]
        ]
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Double {
        guard let ch = buffer.floatChannelData?[0] else { return 0.0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0.0 }
        var sum: Double = 0
        for i in 0..<n {
            let v = Double(ch[i])
            sum += v * v
        }
        return sqrt(sum / Double(n))
    }

    private nonisolated static func convertToPCM16(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> Data? {
        let ratio = targetFormat.sampleRate / max(buffer.format.sampleRate, 1)
        let outCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return nil }

        var provided = false
        var convError: NSError?
        converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard convError == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: int16Ptr, count: Int(outBuf.frameLength) * MemoryLayout<Int16>.size)
    }
}
