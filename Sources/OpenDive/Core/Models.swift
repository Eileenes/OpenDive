// Core/Models.swift
// 定义 OpenDive 核心数据结构：会话状态机、动作原语、屏幕标注原语、感知帧与增量 AX 树

import Foundation
import CoreGraphics

/// 会话运行状态机
enum SessionState: String, Codable {
    case idle = "idle"                         // 空闲待命
    case capturing = "capturing"               // 正在采集画面与上下文
    case thinking = "thinking"                 // 等待模型决策
    case awaitingApproval = "awaiting_approval"// 挂起等待用户审批高危动作
    case executing = "executing"               // 正在执行键鼠或标注动作
    case interrupted = "interrupted"           // 已被用户物理鼠标或双击 Esc 接管中断
    case error = "error"                       // 执行异常
}

/// 归一化点坐标（范围 0.0 ~ 1.0，原点位于目标显示器左上角）
struct NormalizedPoint: Codable, Equatable {
    var x: Double
    var y: Double

    /// 将坐标钳制在合法范围 [0, 1]
    func clamped() -> NormalizedPoint {
        NormalizedPoint(x: min(max(x, 0.0), 1.0), y: min(max(y, 0.0), 1.0))
    }
}

/// 归一化矩形区域（范围 0.0 ~ 1.0，原点位于目标显示器左上角）
struct NormalizedRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// 屏幕标注图形类型
enum OverlayShapeKind: String, Codable {
    case box = "box"           // 高亮框选区域
    case circle = "circle"     // 圆形圈注焦点
    case arrow = "arrow"       // 指向箭头（从起点指向目标）
    case label = "label"       // 悬浮文字步骤标签
    case ripple = "ripple"     // 点击波纹光环
}

/// 屏幕标注指令（可由模型、演示器或 MCP 工具直接下发）
struct OverlayAnnotation: Codable, Identifiable, Equatable {
    var id: String
    var kind: OverlayShapeKind
    var rect: NormalizedRect?          // box / circle 可用矩形表示区域
    var point: NormalizedPoint?        // circle / label / ripple 中心点
    var fromPoint: NormalizedPoint?    // arrow 起点
    var toPoint: NormalizedPoint?      // arrow 终点
    var radius: Double?                // circle / ripple 归一化半径（相对屏幕宽度，默认 0.035）
    var text: String?                  // 可选标注文字
    var colorHex: String?              // 颜色十六进制，默认 "#22D3EE"
    var ttlSeconds: Double             // 自动淡出时长（秒）
    var displayIndex: Int              // 目标显示器序号（0 为主屏）
    var createdAt: Date
    // 可选窗口锚定信息：绑定后标注会随目标窗口拖动而实时平滑跟随
    var anchorWindowID: UInt32?
    var anchorWindowOrigin: NormalizedPoint?

    init(
        id: String = UUID().uuidString,
        kind: OverlayShapeKind,
        rect: NormalizedRect? = nil,
        point: NormalizedPoint? = nil,
        fromPoint: NormalizedPoint? = nil,
        toPoint: NormalizedPoint? = nil,
        radius: Double? = nil,
        text: String? = nil,
        colorHex: String? = "#22D3EE",
        ttlSeconds: Double = 4.0,
        displayIndex: Int = 0,
        createdAt: Date = Date(),
        anchorWindowID: UInt32? = nil,
        anchorWindowOrigin: NormalizedPoint? = nil
    ) {
        self.id = id
        self.kind = kind
        self.rect = rect
        self.point = point
        self.fromPoint = fromPoint
        self.toPoint = toPoint
        self.radius = radius
        self.text = text
        self.colorHex = colorHex
        self.ttlSeconds = ttlSeconds
        self.displayIndex = displayIndex
        self.createdAt = createdAt
        self.anchorWindowID = anchorWindowID
        self.anchorWindowOrigin = anchorWindowOrigin
    }
}

/// 支持执行的桌面动作类型
enum DesktopActionType: String, Codable {
    case move = "move"                 // 平滑移动鼠标到 (x, y)
    case click = "click"               // 左键单击
    case doubleClick = "double_click"  // 左键双击
    case rightClick = "right_click"    // 右键单击
    case drag = "drag"                 // 从 (x, y) 拖拽到 (toX, toY)
    case scroll = "scroll"             // 在 (x, y) 处滚轮滚动 (deltaX, deltaY)
    case typeText = "type_text"        // 安全文本输入（规避中文输入法乱码）
    case keyCombo = "key_combo"        // 快捷键或单键（如 ["cmd", "c"]、["return"]）
    case wait = "wait"                 // 延时等待（毫秒）
    case annotate = "annotate"         // 在屏幕上绘制引导标注
    case clearOverlay = "clear_overlay"// 清除所有标注
    case finish = "finish"             // 结束当前任务并汇报总结
}

/// 单条桌面动作原语（支持批量编排 Action Chunking）
struct DesktopAction: Codable, Equatable {
    var type: DesktopActionType
    var x: Double?                     // 归一化 X（0.0 ~ 1.0）
    var y: Double?                     // 归一化 Y（0.0 ~ 1.0）
    var toX: Double?                   // 拖拽/箭头终点 X
    var toY: Double?                   // 拖拽/箭头终点 Y
    var width: Double?                 // 框选宽度
    var height: Double?                // 框选高度
    var deltaX: Int?                   // 横向滚动量
    var deltaY: Int?                   // 纵向滚动量（正数向上，负数向下）
    var text: String?                  // 输入文本、标注文案或任务总结
    var keys: [String]?                // 按键组合，如 ["cmd", "space"]
    var durationMs: Int?               // 移动/等待耗时（毫秒）
    var shape: OverlayShapeKind?       // annotate 时使用的图形类型
    var colorHex: String?              // annotate 颜色
    var ttlSeconds: Double?            // annotate 存活时间
    var displayIndex: Int?             // 目标显示器序号，默认 0
    var label: String?                 // 本步执行前在屏幕显示的简短说明
}

/// 采集到的单帧屏幕快照元数据
struct CapturedFrame: Codable {
    var frameID: UInt64
    var timestamp: TimeInterval
    var displayIndex: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var logicalWidth: Double
    var logicalHeight: Double
    var scaleFactor: Double
    var changeScore: Double            // 与上一帧的归一化像素变化分（0.0 ~ 1.0）
    var jpegBase64: String?            // 按需编码的 JPEG Base64
    var savedPath: String?             // 如落盘缓存则记录本地路径
}

/// 轻量无障碍控件节点（用于构建紧凑 UI 树与增量 Diff）
struct AXNodeSummary: Codable, Equatable {
    var id: String                     // 稳定短标识（角色+路径哈希）
    var role: String                   // 如 AXButton / AXTextField
    var title: String?
    var valuePreview: String?
    var frame: NormalizedRect?
    var isFocused: Bool
    var isSecure: Bool                 // 是否为密码输入框
}

/// 前台应用无障碍上下文快照与增量变更
struct AXPerceptionSnapshot: Codable {
    var revision: UInt64
    var timestamp: TimeInterval
    var frontmostAppName: String
    var frontmostBundleID: String
    var frontmostPID: Int32
    var hasSecureInputFocus: Bool      // 当前焦点是否处于安全密码框
    var compactText: String            // 受行数预算控制的紧凑 UI 树文本
    var diffText: String               // 与上一版本的增量变更文本
    var nodeCount: Int
}

/// 单轮模型决策返回（支持一次下发多步 Action Chunking）
struct AgentTurnResponse: Codable {
    var thought: String?               // 模型简要思考说明
    var actions: [DesktopAction]       // 连续执行的动作批次
    var done: Bool                     // 是否已全部完成
    var summary: String?               // 完成后给用户的总结
}

/// 运行期执行日志条目
struct ExecutionLogEntry: Identifiable, Codable {
    var id: String = UUID().uuidString
    var timestamp: Date = Date()
    var level: String                  // info / action / warn / error / interrupt
    var message: String
}

/// 对外暴露的实时状态摘要（供 UI 与 MCP 工具读取）
struct OpenDiveStatusSnapshot: Codable {
    var state: SessionState
    var isStreaming: Bool
    var latestFrameID: UInt64
    var latestFrameChangeScore: Double
    var activeAnnotationsCount: Int
    var accessibilityGranted: Bool
    var screenRecordingGranted: Bool
    var activeProvider: String
    var hasAPIKeyConfigured: Bool
    var currentTask: String?
    var lastInterruptReason: String?
    var frontmostApp: String?
    var voiceActive: Bool?
    var pendingApprovalSummary: String?
    var helperAgentEnabled: Bool?
}

/// 高危动作审批请求（绑定精确执行作用域，防止作用域漂移）
struct ApprovalRequest: Identifiable, Equatable {
    var id: String = UUID().uuidString
    var riskLevel: String              // high / critical
    var riskReason: String             // 触发的具体安全规则说明
    var targetApp: String              // 当前前台目标应用名
    var actionSummary: String          // 待执行动作人类可读摘要
    var action: DesktopAction          // 精确绑定的单条动作载荷
    var createdAt: Date = Date()
}

/// 用户对高危动作审批弹窗的裁决
enum ApprovalDecision: String {
    case approveOnce = "approve_once"  // 批准仅执行这一次
    case denyStep = "deny_step"        // 跳过当前一步，继续后续安全步骤
    case abortTask = "abort_task"      // 立即中止整个任务
}

/// 实时语音通道状态
enum VoiceSessionState: String, Codable {
    case off = "off"                   // 未开启语音
    case connecting = "connecting"     // 正在建立实时全双工 WebSocket
    case listening = "listening"       // 全双工收音中（随时说话即打断/纠偏）
    case speaking = "speaking"         // AI 正在实时语音播报（支持人声插话打断）
    case localMonitor = "local_monitor"// 本地麦克风 VAD 监听演示模式（无需 API Key）
    case error = "error"               // 语音通道异常
}

/// SQLite 持久化的任务会话记录
struct HistorySessionRecord: Identifiable, Codable {
    var id: String
    var task: String
    var mode: String                   // byok / voice / demo / mcp
    var provider: String
    var status: String                 // running / completed / interrupted / error
    var startedAt: TimeInterval
    var endedAt: TimeInterval?
    var summary: String?
    var eventCount: Int
}

/// SQLite 持久化的会话时间线事件（用于检查点与 Overlay 轨迹视觉回放）
struct HistoryEventRecord: Identifiable, Codable {
    var id: Int64
    var sessionID: String
    var seq: Int
    var timestamp: TimeInterval
    var kind: String                   // thought / action / annotation / approval / interrupt / voice / frame
    var summary: String
    var payloadJSON: String?
    var framePath: String?
}
