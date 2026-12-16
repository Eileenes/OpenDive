// Core/Coordinator.swift
// OpenDive 中枢编排状态机：
// 串联实时流捕获、增量 AX 感知、BYOK 模型决策、Action Chunking 执行、Overlay 标注与物理鼠标毫秒级接管

import Foundation
import AppKit
import Combine

/// 全局核心编排器
@MainActor
final class OpenDiveCoordinator: ObservableObject {
    @Published private(set) var state: SessionState = .idle
    @Published private(set) var currentTask: String? = nil
    @Published private(set) var lastInterruptReason: String? = nil
    @Published private(set) var logs: [ExecutionLogEntry] = []
    @Published private(set) var latestFrontmostApp: String? = nil

    let settings: AppSettings
    let captureEngine: ScreenCaptureEngine
    let axEngine: AXPerceptionEngine
    let overlayManager: OverlayManager
    let physicalGuard: PhysicalInputGuard
    let executor: InputExecutor
    let modelProvider: ModelProviderProtocol
    let historyStore: HistoryStore
    let approvalGate: ActionApprovalGate
    let voiceEngine: VoiceSessionEngine

    private var activeTaskHandle: Task<Void, Never>?
    private var activeSessionID: String?

    init(
        settings: AppSettings = .shared,
        modelProvider: ModelProviderProtocol = BYOKModelProvider()
    ) {
        self.settings = settings
        self.captureEngine = ScreenCaptureEngine()
        self.axEngine = AXPerceptionEngine()
        self.overlayManager = OverlayManager()
        self.physicalGuard = PhysicalInputGuard()
        self.executor = InputExecutor(
            physicalGuard: physicalGuard,
            axEngine: axEngine,
            overlayManager: overlayManager
        )
        self.modelProvider = modelProvider
        self.historyStore = HistoryStore()
        self.approvalGate = ActionApprovalGate()
        self.voiceEngine = VoiceSessionEngine()

        // 绑定物理鼠标/双击 Esc 毫秒接管回调
        self.physicalGuard.onPhysicalTakeover = { [weak self] reason in
            Task { @MainActor in
                self?.interruptExecution(reason: reason)
            }
        }
        self.physicalGuard.start()

        // 绑定全双工实时语音回调（插话打断 Barge-in / 实时动作下发 / 实时画面帧供给）
        self.voiceEngine.onUserSpeechBargeIn = { [weak self] in
            guard let self else { return }
            if self.state == .executing || self.state == .thinking {
                self.interruptExecution(reason: "检测到用户语音插话（Barge-in），已交还控制权")
            } else {
                self.appendLog("info", "语音 VAD：检测到人声输入")
            }
        }
        self.voiceEngine.onReceiveRealtimeActions = { [weak self] actions, note in
            guard let self else { return }
            Task { @MainActor in
                let title = note ?? "实时语音指令"
                self.appendLog("action", "收到 \(title)：\(actions.count) 条动作")
                _ = try? await self.executeDirectActions(actions, sourceMode: "voice", taskTitle: title)
            }
        }
        self.voiceEngine.onRequestCurrentFrameBase64 = { [weak self] in
            guard let self else { return nil }
            let quality = self.settings.config.jpegQuality
            return try? self.captureEngine.captureLatestSnapshot(includeBase64: true, saveToDisk: false, jpegQuality: quality).jpegBase64
        }
        self.voiceEngine.onLog = { [weak self] level, msg in
            self?.appendLog(level, msg)
        }

        appendLog("info", "OpenDive 完整引擎已就绪（含实时语音、审批门、窗口跟随、SQLite 历史与原生 MCP）")
    }

    /// 获取当前实时状态快照（供 UI 和 MCP 工具共享）
    func statusSnapshot() -> OpenDiveStatusSnapshot {
        OpenDiveStatusSnapshot(
            state: state,
            isStreaming: captureEngine.isStreaming,
            latestFrameID: captureEngine.latestFrameID,
            latestFrameChangeScore: captureEngine.latestChangeScore,
            activeAnnotationsCount: overlayManager.store.annotations.count,
            accessibilityGranted: AXPerceptionEngine.hasPermission(),
            screenRecordingGranted: ScreenCaptureEngine.hasPermission(),
            activeProvider: "\(settings.config.providerKind.displayName) / \(settings.config.modelName)",
            hasAPIKeyConfigured: settings.hasAPIKey,
            currentTask: currentTask,
            lastInterruptReason: lastInterruptReason,
            frontmostApp: latestFrontmostApp,
            voiceActive: voiceEngine.voiceState != .off && voiceEngine.voiceState != .error,
            pendingApprovalSummary: approvalGate.pendingRequest?.riskReason,
            helperAgentEnabled: HelperAgentManager.shared.isEnabled
        )
    }

    /// 确保 ScreenCaptureKit 实时流处于运行态
    func ensureStreamingStarted() async throws {
        if !captureEngine.isStreaming {
            try await captureEngine.startStreaming(displayIndex: 0, settings: settings.config)
            appendLog("info", "ScreenCaptureKit 实时流已启动（目标 \(settings.config.captureFPS) FPS，已自动排除本机浮窗与隐私列表）")
        }
    }

    /// 停止实时画面流
    func stopStreaming() async {
        await captureEngine.stopStreaming()
        appendLog("info", "ScreenCaptureKit 实时流已停止")
    }

    /// 毫秒级接管中断：取消异步任务、立刻释放按住的键鼠、解除武装并给出醒目横幅反馈
    func interruptExecution(reason: String) {
        guard state == .executing || state == .capturing || state == .thinking || state == .awaitingApproval else {
            return
        }
        approvalGate.cancelPending()
        executor.cancelAndReleaseHeldInputs()
        physicalGuard.setArmed(false)
        activeTaskHandle?.cancel()
        activeTaskHandle = nil

        if let sid = activeSessionID {
            historyStore.appendEvent(sessionID: sid, kind: "interrupt", summary: reason)
            historyStore.finishSession(sessionID: sid, status: "interrupted", summary: reason)
            activeSessionID = nil
        }

        state = .interrupted
        lastInterruptReason = reason
        overlayManager.setActiveBorder(false)
        overlayManager.updateAgentCursor(visible: false)
        overlayManager.showBanner("已交还控制权：\(reason)", accentHex: "#F59E0B", duration: 3.0)
        voiceEngine.speakLocalNotice("已交还控制权")
        appendLog("interrupt", reason)
    }

    /// 手动急停并回到 idle
    func stopAndReset(reason: String = "用户手动停止") {
        approvalGate.cancelPending()
        executor.cancelAndReleaseHeldInputs()
        physicalGuard.setArmed(false)
        activeTaskHandle?.cancel()
        activeTaskHandle = nil
        if let sid = activeSessionID {
            historyStore.appendEvent(sessionID: sid, kind: "interrupt", summary: reason)
            historyStore.finishSession(sessionID: sid, status: "interrupted", summary: reason)
            activeSessionID = nil
        }
        state = .idle
        currentTask = nil
        overlayManager.setActiveBorder(false)
        overlayManager.updateAgentCursor(visible: false)
        overlayManager.showBanner(reason, accentHex: "#94A3B8", duration: 2.0)
        appendLog("info", reason)
    }

    /// 一键开关全双工实时语音（若具备录屏权限同步启动画面流）
    func toggleVoiceMode() {
        Task {
            if voiceEngine.voiceState == .off || voiceEngine.voiceState == .error {
                if ScreenCaptureEngine.hasPermission() && !captureEngine.isStreaming {
                    try? await ensureStreamingStarted()
                }
            }
            await voiceEngine.toggleVoiceSession(settings: settings.config, apiKey: settings.apiKey)
        }
    }

    /// 提交自然语言任务（已配 API Key 则跑真实视觉闭环；未配 Key 则给出清晰引导）
    func runNaturalLanguageTask(_ taskText: String) {
        let trimmed = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard settings.hasAPIKey else {
            overlayManager.showBanner("尚未配置 API Key，请先点击「设置」填写，或点击「闭环演示」体验原生能力", accentHex: "#F59E0B", duration: 3.6)
            appendLog("warn", "任务「\(trimmed)」未启动：尚未填写模型 API Key")
            return
        }

        startManagedTask(title: trimmed, mode: "byok") { [weak self] in
            guard let self else { return }
            try await self.ensureStreamingStarted()
            var actionLogs: [String] = []
            let maxSteps = max(1, self.settings.config.maxStepsPerTask)

            for step in 0..<maxSteps {
                if Task.isCancelled { return }

                // 1. 感知：FrameFence 帧对齐 + 获取最新 JPEG + 后台增量 AX 树
                self.state = .capturing
                let prevFrameID = self.captureEngine.latestFrameID
                _ = await self.captureEngine.waitForFreshFrame(after: prevFrameID, timeoutMs: 800)
                let frame = try self.captureEngine.captureLatestSnapshot(
                    includeBase64: true,
                    saveToDisk: true,
                    jpegQuality: self.settings.config.jpegQuality
                )
                var axSnap: AXPerceptionSnapshot? = nil
                if self.settings.config.enableAXDiff {
                    let snap = await self.axEngine.captureSnapshot()
                    axSnap = snap
                    self.latestFrontmostApp = snap.frontmostAppName
                }
                if let sid = self.activeSessionID {
                    self.historyStore.appendEvent(
                        sessionID: sid,
                        kind: "frame",
                        summary: "第 \(step + 1) 步感知（帧 #\(frame.frameID)，前台：\(axSnap?.frontmostAppName ?? "-")）",
                        framePath: frame.savedPath
                    )
                }

                if Task.isCancelled { return }

                // 2. 决策：把最新画面 + 增量 AX 摘要交给 BYOK 模型
                self.state = .thinking
                self.appendLog("info", "第 \(step + 1) 轮：向 \(self.settings.config.modelName) 请求决策…")
                let turn = try await self.modelProvider.decideNextTurn(
                    context: TurnContext(
                        task: trimmed,
                        stepIndex: step,
                        frame: frame,
                        axSnapshot: axSnap,
                        recentActionLogs: actionLogs
                    ),
                    settings: self.settings.config,
                    apiKey: self.settings.apiKey
                )

                if let thought = turn.thought, !thought.isEmpty {
                    self.appendLog("info", "思考：\(thought)")
                    if let sid = self.activeSessionID {
                        self.historyStore.appendEvent(sessionID: sid, kind: "thought", summary: thought)
                    }
                }

                // 3. 执行：批量执行动作（Action Chunking），期间武装物理鼠标接管守卫与高危审批门
                if !turn.actions.isEmpty {
                    try await self.executeActionBatch(turn.actions, actionLogs: &actionLogs)
                }

                if turn.done {
                    let doneText = turn.summary ?? "任务已完成"
                    self.overlayManager.showBanner("已完成：\(doneText)", accentHex: "#10B981", duration: 3.5)
                    self.appendLog("info", "任务完成：\(doneText)")
                    if let sid = self.activeSessionID {
                        self.historyStore.finishSession(sessionID: sid, status: "completed", summary: doneText)
                        self.activeSessionID = nil
                    }
                    break
                }
            }
        }
    }

    /// 零 API Key 即可验证全套底层能力的「交互式闭环演示」：
    /// 验证 ScreenCaptureKit 采集 + AX 感知 + 窗口跟随 Overlay 标注 + 拟人化虚拟光标滑行 + 高危审批门 + 物理鼠标/双 Esc 毫秒级接管 + SQLite 历史回放
    func runInteractiveDemo() {
        startManagedTask(title: "原生底座全功能演示（随时动鼠标或双击 Esc 接管）", mode: "demo") { [weak self] in
            guard let self else { return }

            // 若已有录屏权限则顺便启动实时流并记录一帧快照进 SQLite 历史
            if ScreenCaptureEngine.hasPermission() {
                try? await self.ensureStreamingStarted()
                let prevID = self.captureEngine.latestFrameID
                _ = await self.captureEngine.waitForFreshFrame(after: prevID, timeoutMs: 800)
                if let snapFrame = try? self.captureEngine.captureLatestSnapshot(includeBase64: false, saveToDisk: true, jpegQuality: 0.7),
                   let sid = self.activeSessionID {
                    self.historyStore.appendEvent(sessionID: sid, kind: "frame", summary: "演示首帧采集（#\(snapFrame.frameID)）", framePath: snapFrame.savedPath)
                }
            }
            let axSnap = await self.axEngine.captureSnapshot()
            self.latestFrontmostApp = axSnap.frontmostAppName
            self.appendLog("info", "演示感知：当前前台应用「\(axSnap.frontmostAppName)」，扫描控件 \(axSnap.nodeCount) 个")

            let demoActions: [DesktopAction] = [
                DesktopAction(
                    type: .annotate, x: 0.28, y: 0.26, width: 0.24, height: 0.16,
                    text: "1. 手绘渐进框选（支持随目标窗口拖动实时跟随）",
                    shape: .box, colorHex: "#22D3EE", ttlSeconds: 6.5
                ),
                DesktopAction(
                    type: .annotate, x: 0.22, y: 0.56, toX: 0.52, toY: 0.42,
                    text: "2. 贝塞尔手绘指引箭头",
                    shape: .arrow, colorHex: "#A78BFA", ttlSeconds: 6.5
                ),
                DesktopAction(
                    type: .annotate, x: 0.68, y: 0.48,
                    text: "3. 圆形焦点圈注（移动物理鼠标或双按 Esc 将毫秒急停）",
                    shape: .circle, colorHex: "#34D399", ttlSeconds: 7.0
                ),
                DesktopAction(type: .move, x: 0.35, y: 0.34, durationMs: 650, label: "巡航阶段 1/3"),
                DesktopAction(type: .wait, durationMs: 420),
                DesktopAction(type: .move, x: 0.68, y: 0.48, durationMs: 800, label: "巡航阶段 2/3（动鼠标可秒打断）"),
                DesktopAction(type: .wait, durationMs: 420),
                DesktopAction(type: .move, x: 0.50, y: 0.64, durationMs: 700, label: "巡航阶段 3/3"),
                DesktopAction(type: .finish, text: "全链路演示完成，轨迹已自动写入 SQLite 历史可随时回放！")
            ]

            var logsBuf: [String] = []
            try await self.executeActionBatch(demoActions, actionLogs: &logsBuf)
        }
    }

    /// 安全测试「高危动作审批弹窗」：模拟触发一条高危删除拦截，用户点拒绝/批准都不会真的删任何文件
    func runApprovalGateSelfTest() {
        Task { @MainActor in
            let mockAction = DesktopAction(
                type: .typeText,
                text: "rm -rf /tmp/opendive_dryrun_demo（仅模拟审批测试，不会实际执行）",
                label: "高危审批门模拟演示"
            )
            let req = approvalGate.evaluateRisk(
                action: mockAction,
                frontmostAppName: latestFrontmostApp ?? "Terminal",
                frontmostBundleID: "com.apple.Terminal"
            ) ?? ApprovalRequest(
                riskLevel: "critical",
                riskReason: "高危审批门自检演示",
                targetApp: "Terminal",
                actionSummary: "模拟删除命令拦截",
                action: mockAction
            )

            let prevState = state
            state = .awaitingApproval
            appendLog("warn", "触发高危审批演示：\(req.riskReason)")
            let decision = await approvalGate.requestApproval(req)
            state = prevState
            let msg: String
            switch decision {
            case .approveOnce: msg = "审批自检结果：已批准仅本次（演示模式未真实执行命令）"
            case .denyStep: msg = "审批自检结果：已安全跳过高危步骤"
            case .abortTask: msg = "审批自检结果：已立即中止任务"
            }
            overlayManager.showBanner(msg, accentHex: decision == .approveOnce ? "#10B981" : "#F59E0B", duration: 3.0)
            appendLog("info", msg)
        }
    }

    /// 在透明 Overlay 上视觉回放某次历史会话的所有标注与光标轨迹（不会产生真实键鼠点击）
    func replayHistorySession(sessionID: String) {
        let events = historyStore.fetchEvents(sessionID: sessionID)
        let actionEvents = events.filter { $0.kind == "action" || $0.kind == "annotation" }
        guard !actionEvents.isEmpty else {
            overlayManager.showBanner("该次历史会话没有可回放的屏幕轨迹记录", accentHex: "#94A3B8", duration: 2.5)
            return
        }

        Task { @MainActor in
            overlayManager.clearAll()
            overlayManager.showBanner("正在视觉回放历史轨迹（\(actionEvents.count) 步，仅演示不点击）", accentHex: "#818CF8", duration: 3.0)
            let decoder = JSONDecoder()

            for (idx, ev) in actionEvents.enumerated() {
                if let jsonStr = ev.payloadJSON,
                   let data = jsonStr.data(using: .utf8),
                   let act = try? decoder.decode(DesktopAction.self, from: data) {
                    if act.type == .annotate {
                        let shape = act.shape ?? (act.width != nil ? .box : .circle)
                        let rect = (act.x != nil && act.y != nil && act.width != nil && act.height != nil)
                            ? NormalizedRect(x: act.x!, y: act.y!, width: act.width!, height: act.height!)
                            : nil
                        let pt = (act.x != nil && act.y != nil) ? NormalizedPoint(x: act.x!, y: act.y!).clamped() : nil
                        let toPt = (act.toX != nil && act.toY != nil) ? NormalizedPoint(x: act.toX!, y: act.toY!).clamped() : nil
                        overlayManager.addAnnotation(OverlayAnnotation(
                            kind: shape,
                            rect: rect,
                            point: pt,
                            fromPoint: shape == .arrow ? pt : nil,
                            toPoint: shape == .arrow ? toPt : nil,
                            text: "[回放 #\(idx + 1)] \(act.text ?? act.label ?? "")",
                            colorHex: act.colorHex ?? "#818CF8",
                            ttlSeconds: 3.5,
                            displayIndex: act.displayIndex ?? 0
                        ))
                    } else if let x = act.x, let y = act.y {
                        let pt = NormalizedPoint(x: x, y: y).clamped()
                        overlayManager.updateAgentCursor(visible: true, point: pt, displayIndex: act.displayIndex ?? 0, statusText: "回放 #\(idx + 1) \(act.type.rawValue)", isClicking: act.type == .click)
                        if act.type == .click || act.type == .doubleClick || act.type == .rightClick {
                            overlayManager.triggerClickRipple(at: pt, displayIndex: act.displayIndex ?? 0, label: act.label ?? act.type.rawValue)
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
            overlayManager.updateAgentCursor(visible: false)
            overlayManager.showBanner("历史轨迹视觉回放完毕", accentHex: "#10B981", duration: 2.2)
        }
    }

    /// 供 MCP 或实时语音工具直接同步调用单批动作（带高危审批门 + 物理接管保护 + SQLite 留痕）
    func executeDirectActions(_ actions: [DesktopAction], sourceMode: String = "mcp", taskTitle: String = "外部指令执行") async throws -> [String] {
        guard state == .idle || state == .interrupted || state == .error else {
            throw InputExecutorError.invalidActionParameters("当前引擎正忙（状态：\(state.rawValue)），请先等待或调用 opendive_stop。")
        }

        let sid = historyStore.beginSession(
            task: taskTitle,
            mode: sourceMode,
            provider: "\(settings.config.providerKind.displayName) / \(settings.config.modelName)"
        )
        activeSessionID = sid

        executor.resetCancellation()
        lastInterruptReason = nil
        state = .executing
        overlayManager.setActiveBorder(true)
        physicalGuard.setArmed(true, thresholdPx: settings.config.takeoverThresholdPx)

        defer {
            physicalGuard.setArmed(false)
            overlayManager.setActiveBorder(false)
            overlayManager.updateAgentCursor(visible: false)
            if state == .executing {
                state = .idle
                if activeSessionID == sid {
                    historyStore.finishSession(sessionID: sid, status: "completed", summary: "执行完成")
                    activeSessionID = nil
                }
            }
        }

        var actionLogs: [String] = []
        try await executeActionBatch(actions, actionLogs: &actionLogs)
        return actionLogs
    }

    /// 执行一批动作（含高危动作审批拦截、窗口跟随标注、SQLite 事件留痕）
    private func executeActionBatch(_ actions: [DesktopAction], actionLogs: inout [String]) async throws {
        state = .executing
        executor.resetCancellation()
        physicalGuard.setArmed(true, thresholdPx: settings.config.takeoverThresholdPx)
        defer {
            physicalGuard.setArmed(false)
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontName = frontApp?.localizedName ?? (latestFrontmostApp ?? "")
        let frontBundle = frontApp?.bundleIdentifier ?? ""

        for act in actions {
            if Task.isCancelled { throw InputExecutorError.cancelledByUser }

            // 高危动作审批门检查
            if settings.config.enableApprovalGate,
               let approvalReq = approvalGate.evaluateRisk(action: act, frontmostAppName: frontName, frontmostBundleID: frontBundle) {
                physicalGuard.setArmed(false)
                state = .awaitingApproval
                appendLog("warn", "高危动作挂起等待审批：\(approvalReq.riskReason)")
                if let sid = activeSessionID {
                    historyStore.appendEvent(sessionID: sid, kind: "approval", summary: "请求审批：\(approvalReq.riskReason)")
                }

                let decision = await approvalGate.requestApproval(approvalReq)
                if let sid = activeSessionID {
                    historyStore.appendEvent(sessionID: sid, kind: "approval", summary: "审批结果：\(decision.rawValue)")
                }

                switch decision {
                case .approveOnce:
                    appendLog("info", "用户已批准本次高危动作，继续执行")
                    state = .executing
                    physicalGuard.setArmed(true, thresholdPx: settings.config.takeoverThresholdPx)
                case .denyStep:
                    appendLog("warn", "用户跳过高危动作：\(act.type.rawValue)")
                    actionLogs.append("skipped(\(act.type.rawValue))")
                    state = .executing
                    physicalGuard.setArmed(true, thresholdPx: settings.config.takeoverThresholdPx)
                    continue
                case .abortTask:
                    throw InputExecutorError.cancelledByUser
                }
            }

            let desc = "\(act.type.rawValue)" + (act.label.map { " (\($0))" } ?? "")
            appendLog("action", "执行：\(desc)")

            if let sid = activeSessionID {
                let payloadStr: String? = {
                    guard let d = try? JSONEncoder().encode(act) else { return nil }
                    return String(data: d, encoding: .utf8)
                }()
                historyStore.appendEvent(
                    sessionID: sid,
                    kind: act.type == .annotate ? "annotation" : "action",
                    summary: desc,
                    payloadJSON: payloadStr
                )
            }

            try await executor.execute(
                action: act,
                showAgentCursor: settings.config.showAgentCursor,
                followFrontmostWindow: settings.config.enableWindowFollowing
            )
            actionLogs.append(desc)
        }
    }

    /// 统一托管生命周期的任务启动包装器
    private func startManagedTask(title: String, mode: String = "byok", body: @escaping () async throws -> Void) {
        stopAndReset(reason: "切换新任务")
        let sid = historyStore.beginSession(
            task: title,
            mode: mode,
            provider: "\(settings.config.providerKind.displayName) / \(settings.config.modelName)"
        )
        activeSessionID = sid
        currentTask = title
        lastInterruptReason = nil
        state = .capturing
        overlayManager.setActiveBorder(true)
        overlayManager.showBanner("OpenDive 运行中 · 动鼠标或双击 Esc 随时接管", accentHex: "#22D3EE", duration: 2.8)
        appendLog("info", "开始任务：\(title)")

        activeTaskHandle = Task { [weak self] in
            guard let self else { return }
            do {
                try await body()
                if self.state != .interrupted {
                    self.state = .idle
                    if self.activeSessionID == sid {
                        self.historyStore.finishSession(sessionID: sid, status: "completed", summary: "执行完成")
                        self.activeSessionID = nil
                    }
                }
            } catch InputExecutorError.cancelledByUser {
                // 已由 interruptExecution 处理状态与提示
            } catch is CancellationError {
                // 任务被显式取消
            } catch {
                self.state = .error
                self.overlayManager.showBanner("执行出错：\(error.localizedDescription)", accentHex: "#EF4444", duration: 4.0)
                self.appendLog("error", error.localizedDescription)
                if self.activeSessionID == sid {
                    self.historyStore.finishSession(sessionID: sid, status: "error", summary: error.localizedDescription)
                    self.activeSessionID = nil
                }
            }
            self.physicalGuard.setArmed(false)
            self.overlayManager.setActiveBorder(false)
            self.overlayManager.updateAgentCursor(visible: false)
            self.currentTask = nil
            self.activeTaskHandle = nil
        }
    }

    func appendLog(_ level: String, _ message: String) {
        logs.append(ExecutionLogEntry(level: level, message: message))
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
    }

    /// 更新当前记录的前台应用名称
    func updateFrontmostApp(_ appName: String) {
        latestFrontmostApp = appName
    }
}
