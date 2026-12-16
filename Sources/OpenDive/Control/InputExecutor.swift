// Control/InputExecutor.swift
// macOS 原生键鼠混合执行器（CGEvent + AXUIElement）：
// 特性：多显示器/Retina 归一化坐标映射、缓动平滑移动、中文 IME 无乱码输入、
// 密码框自动避让、按住键/鼠标状态追踪与中断自动释放

import Foundation
import AppKit
import CoreGraphics
import Carbon.HIToolbox

/// 输入执行错误定义
enum InputExecutorError: LocalizedError {
    case accessibilityDenied
    case cancelledByUser
    case secureInputProtected
    case invalidActionParameters(String)

    var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "未获得辅助功能权限，无法执行桌面操作。"
        case .cancelledByUser:
            return "执行已被用户接管中断。"
        case .secureInputProtected:
            return "检测到当前焦点位于安全密码框，出于安全保护拒绝自动输入。"
        case .invalidActionParameters(let msg):
            return "动作参数不完整：\(msg)"
        }
    }
}

/// 桌面键鼠执行引擎
final class InputExecutor {
    private let physicalGuard: PhysicalInputGuard
    private let axEngine: AXPerceptionEngine
    private let overlayManager: OverlayManager

    private let stateLock = NSLock()
    private var cancelRequested: Bool = false
    private var heldKeyCodes: Set<CGKeyCode> = []
    private var heldMouseButtons: Set<CGMouseButton> = []
    private var lastKnownCursorCGPoint: CGPoint = CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)

    init(physicalGuard: PhysicalInputGuard, axEngine: AXPerceptionEngine, overlayManager: OverlayManager) {
        self.physicalGuard = physicalGuard
        self.axEngine = axEngine
        self.overlayManager = overlayManager
    }

    /// 重置取消标记，开始新一批执行
    func resetCancellation() {
        stateLock.lock()
        cancelRequested = false
        stateLock.unlock()
    }

    /// 立即请求中止并释放所有可能按住的键/鼠标按钮（防止拖拽或快捷键卡死）
    func cancelAndReleaseHeldInputs() {
        stateLock.lock()
        cancelRequested = true
        let keysToRelease = heldKeyCodes
        let buttonsToRelease = heldMouseButtons
        heldKeyCodes.removeAll()
        heldMouseButtons.removeAll()
        let pt = lastKnownCursorCGPoint
        stateLock.unlock()

        for btn in buttonsToRelease {
            let upType: CGEventType = (btn == .right) ? .rightMouseUp : .leftMouseUp
            postMouseEvent(type: upType, at: pt, button: btn)
        }
        for keyCode in keysToRelease {
            postKeyEvent(keyCode: keyCode, keyDown: false, flags: [])
        }
    }

    private func isCancelled() -> Bool {
        stateLock.lock()
        let c = cancelRequested
        stateLock.unlock()
        return c
    }

    /// 执行单条桌面动作（支持在任何子步间被毫秒级打断）
    func execute(action: DesktopAction, showAgentCursor: Bool, followFrontmostWindow: Bool = false) async throws {
        if isCancelled() { throw InputExecutorError.cancelledByUser }

        let displayIndex = action.displayIndex ?? 0

        switch action.type {
        case .annotate:
            let shape = action.shape ?? (action.width != nil ? .box : .circle)
            let rect: NormalizedRect? = {
                if let x = action.x, let y = action.y, let w = action.width, let h = action.height {
                    return NormalizedRect(x: x, y: y, width: w, height: h)
                }
                return nil
            }()
            let pt = (action.x != nil && action.y != nil) ? NormalizedPoint(x: action.x!, y: action.y!).clamped() : nil
            let toPt = (action.toX != nil && action.toY != nil) ? NormalizedPoint(x: action.toX!, y: action.toY!).clamped() : nil
            let annotation = OverlayAnnotation(
                kind: shape,
                rect: rect,
                point: pt,
                fromPoint: shape == .arrow ? pt : nil,
                toPoint: shape == .arrow ? toPt : nil,
                text: action.text ?? action.label,
                colorHex: action.colorHex ?? "#22D3EE",
                ttlSeconds: action.ttlSeconds ?? 4.0,
                displayIndex: displayIndex
            )
            await MainActor.run {
                _ = overlayManager.addAnnotation(annotation, attachToFrontmostWindow: followFrontmostWindow)
            }

        case .clearOverlay:
            await MainActor.run {
                overlayManager.clearAll()
            }

        case .wait:
            let ms = max(10, min(action.durationMs ?? 300, 10_000))
            try await sleepCancellable(ms: ms)

        case .move:
            guard let nx = action.x, let ny = action.y else {
                throw InputExecutorError.invalidActionParameters("move 缺少 x / y")
            }
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            try await smoothMove(
                to: NormalizedPoint(x: nx, y: ny).clamped(),
                displayIndex: displayIndex,
                durationMs: action.durationMs ?? 240,
                statusLabel: action.label ?? "移动中",
                showAgentCursor: showAgentCursor
            )

        case .click, .doubleClick, .rightClick:
            guard let nx = action.x, let ny = action.y else {
                throw InputExecutorError.invalidActionParameters("click 缺少 x / y")
            }
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            let norm = NormalizedPoint(x: nx, y: ny).clamped()
            try await smoothMove(
                to: norm,
                displayIndex: displayIndex,
                durationMs: action.durationMs ?? 200,
                statusLabel: action.label ?? "点击",
                showAgentCursor: showAgentCursor
            )
            if isCancelled() { throw InputExecutorError.cancelledByUser }

            let cgPt = toCGPoint(normalized: norm, displayIndex: displayIndex)
            await MainActor.run {
                if showAgentCursor {
                    overlayManager.updateAgentCursor(visible: true, point: norm, displayIndex: displayIndex, statusText: action.label ?? "点击", isClicking: true)
                }
                overlayManager.triggerClickRipple(at: norm, displayIndex: displayIndex, label: action.label)
            }

            switch action.type {
            case .click:
                performClick(at: cgPt, button: .left, clickCount: 1)
            case .doubleClick:
                performClick(at: cgPt, button: .left, clickCount: 2)
            case .rightClick:
                performClick(at: cgPt, button: .right, clickCount: 1)
            default:
                break
            }
            try await sleepCancellable(ms: 80)
            await MainActor.run {
                if showAgentCursor {
                    overlayManager.updateAgentCursor(visible: true, point: norm, displayIndex: displayIndex, isClicking: false)
                }
            }

        case .drag:
            guard let sx = action.x, let sy = action.y, let ex = action.toX, let ey = action.toY else {
                throw InputExecutorError.invalidActionParameters("drag 缺少起点或终点坐标")
            }
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            let startNorm = NormalizedPoint(x: sx, y: sy).clamped()
            let endNorm = NormalizedPoint(x: ex, y: ey).clamped()
            try await smoothMove(to: startNorm, displayIndex: displayIndex, durationMs: 180, statusLabel: action.label ?? "拖拽起点", showAgentCursor: showAgentCursor)
            if isCancelled() { throw InputExecutorError.cancelledByUser }

            let startCG = toCGPoint(normalized: startNorm, displayIndex: displayIndex)
            let endCG = toCGPoint(normalized: endNorm, displayIndex: displayIndex)

            trackMouseDown(.left, at: startCG)
            postMouseEvent(type: .leftMouseDown, at: startCG, button: .left)
            try await sleepCancellable(ms: 60)

            let steps = max(10, (action.durationMs ?? 360) / 16)
            for i in 1...steps {
                if isCancelled() {
                    cancelAndReleaseHeldInputs()
                    throw InputExecutorError.cancelledByUser
                }
                let t = easeInOut(Double(i) / Double(steps))
                let curX = startCG.x + (endCG.x - startCG.x) * t
                let curY = startCG.y + (endCG.y - startCG.y) * t
                let curCG = CGPoint(x: curX, y: curY)
                physicalGuard.recordAgentCursorPosition(curCG)
                postMouseEvent(type: .leftMouseDragged, at: curCG, button: .left)
                if showAgentCursor {
                    let curNorm = NormalizedPoint(
                        x: startNorm.x + (endNorm.x - startNorm.x) * t,
                        y: startNorm.y + (endNorm.y - startNorm.y) * t
                    )
                    await MainActor.run {
                        overlayManager.updateAgentCursor(visible: true, point: curNorm, displayIndex: displayIndex, statusText: action.label ?? "拖拽中", isClicking: true)
                    }
                }
                try await sleepCancellable(ms: 14)
            }

            postMouseEvent(type: .leftMouseUp, at: endCG, button: .left)
            untrackMouseUp(.left, at: endCG)

        case .scroll:
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            if let nx = action.x, let ny = action.y {
                try await smoothMove(to: NormalizedPoint(x: nx, y: ny).clamped(), displayIndex: displayIndex, durationMs: 140, statusLabel: action.label ?? "滚动", showAgentCursor: showAgentCursor)
            }
            if isCancelled() { throw InputExecutorError.cancelledByUser }
            let dy = Int32(action.deltaY ?? -5)
            let dx = Int32(action.deltaX ?? 0)
            if let scrollEv = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                scrollEv.setIntegerValueField(.eventSourceUserData, value: PhysicalInputGuard.syntheticEventMagicTag)
                scrollEv.post(tap: .cghidEventTap)
            }

        case .typeText:
            guard let text = action.text, !text.isEmpty else {
                throw InputExecutorError.invalidActionParameters("type_text 缺少 text")
            }
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            // 安全护栏：拒绝向系统密码框输入任何文本
            if axEngine.isSecureInputFocused() {
                throw InputExecutorError.secureInputProtected
            }
            try await typeTextIMEsafe(text)

        case .keyCombo:
            guard let keys = action.keys, !keys.isEmpty else {
                throw InputExecutorError.invalidActionParameters("key_combo 缺少 keys")
            }
            guard AXPerceptionEngine.hasPermission() else { throw InputExecutorError.accessibilityDenied }
            try executeKeyCombo(keys)

        case .finish:
            if let summary = action.text, !summary.isEmpty {
                await MainActor.run {
                    overlayManager.showBanner("已完成：\(summary)", accentHex: "#10B981", duration: 3.5)
                }
            }
        }
    }

    /// 缓动曲线平滑移动鼠标（每 12ms 检查一次物理接管中止标记）
    private func smoothMove(
        to targetNorm: NormalizedPoint,
        displayIndex: Int,
        durationMs: Int,
        statusLabel: String,
        showAgentCursor: Bool
    ) async throws {
        let targetCG = toCGPoint(normalized: targetNorm, displayIndex: displayIndex)
        let startCG = CGEvent(source: nil)?.location ?? lastKnownCursorCGPoint
        let startNorm = toNormalizedPoint(cgPoint: startCG, displayIndex: displayIndex)

        let steps = max(6, min(durationMs / 12, 45))
        for i in 1...steps {
            if isCancelled() { throw InputExecutorError.cancelledByUser }
            let t = easeInOut(Double(i) / Double(steps))
            let curCG = CGPoint(
                x: startCG.x + (targetCG.x - startCG.x) * t,
                y: startCG.y + (targetCG.y - startCG.y) * t
            )
            stateLock.withLock {
                lastKnownCursorCGPoint = curCG
            }

            physicalGuard.recordAgentCursorPosition(curCG)
            postMouseEvent(type: .mouseMoved, at: curCG, button: .left)

            if showAgentCursor {
                let curNorm = NormalizedPoint(
                    x: startNorm.x + (targetNorm.x - startNorm.x) * t,
                    y: startNorm.y + (targetNorm.y - startNorm.y) * t
                )
                await MainActor.run {
                    overlayManager.updateAgentCursor(visible: true, point: curNorm, displayIndex: displayIndex, statusText: statusLabel, isClicking: false)
                }
            }
            try await sleepCancellable(ms: 12)
        }
    }

    /// 中文/Unicode 安全输入：通过剪贴板备份 → 写入 → Cmd+V → 延时还原，彻底规避中文输入法乱码
    private func typeTextIMEsafe(_ text: String) async throws {
        let savedString: String? = await MainActor.run {
            let pb = NSPasteboard.general
            let prev = pb.string(forType: .string)
            pb.clearContents()
            pb.setString(text, forType: .string)
            return prev
        }
        try await sleepCancellable(ms: 35)
        try executeKeyCombo(["cmd", "v"])
        try await sleepCancellable(ms: 110)

        // 还原用户原来的剪贴板文本内容
        if let savedString {
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(savedString, forType: .string)
            }
        }
    }

    /// 执行快捷键组合（例如 ["cmd", "shift", "n"] 或 ["return"]）
    private func executeKeyCombo(_ keys: [String]) throws {
        var flags: CGEventFlags = []
        var mainKeyCode: CGKeyCode?

        for raw in keys {
            let k = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            switch k {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                if let code = mapKeyNameToKeyCode(k) {
                    mainKeyCode = code
                }
            }
        }

        guard let keyCode = mainKeyCode else {
            throw InputExecutorError.invalidActionParameters("无法识别按键组合：\(keys)")
        }

        stateLock.lock()
        heldKeyCodes.insert(keyCode)
        stateLock.unlock()

        postKeyEvent(keyCode: keyCode, keyDown: true, flags: flags)
        usleep(28_000)
        postKeyEvent(keyCode: keyCode, keyDown: false, flags: flags)

        stateLock.lock()
        heldKeyCodes.remove(keyCode)
        stateLock.unlock()
    }

    private func performClick(at point: CGPoint, button: CGMouseButton, clickCount: Int) {
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        for idx in 1...clickCount {
            trackMouseDown(button, at: point)
            postMouseEvent(type: downType, at: point, button: button, clickState: Int64(idx))
            usleep(22_000)
            postMouseEvent(type: upType, at: point, button: button, clickState: Int64(idx))
            untrackMouseUp(button, at: point)
            if idx < clickCount { usleep(35_000) }
        }
    }

    private func postMouseEvent(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.eventSourceUserData, value: PhysicalInputGuard.syntheticEventMagicTag)
        ev.post(tap: .cghidEventTap)
    }

    private func postKeyEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown) else { return }
        ev.flags = flags
        ev.setIntegerValueField(.eventSourceUserData, value: PhysicalInputGuard.syntheticEventMagicTag)
        ev.post(tap: .cghidEventTap)
    }

    private func trackMouseDown(_ button: CGMouseButton, at point: CGPoint) {
        stateLock.lock()
        heldMouseButtons.insert(button)
        lastKnownCursorCGPoint = point
        stateLock.unlock()
    }

    private func untrackMouseUp(_ button: CGMouseButton, at point: CGPoint) {
        stateLock.lock()
        heldMouseButtons.remove(button)
        lastKnownCursorCGPoint = point
        stateLock.unlock()
    }

    /// 归一化 [0, 1] 坐标映射到指定显示器的 Quartz 全局坐标（精确兼容多屏与 Retina）
    private func toCGPoint(normalized: NormalizedPoint, displayIndex: Int) -> CGPoint {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return CGPoint(x: normalized.x * 1440.0, y: normalized.y * 900.0)
        }
        let primaryHeight = screens[0].frame.height
        let targetScreen = screens[min(max(displayIndex, 0), screens.count - 1)]
        let frame = targetScreen.frame
        let cgOriginX = frame.origin.x
        let cgOriginY = primaryHeight - (frame.origin.y + frame.size.height)
        return CGPoint(
            x: cgOriginX + normalized.x * frame.size.width,
            y: cgOriginY + normalized.y * frame.size.height
        )
    }

    private func toNormalizedPoint(cgPoint: CGPoint, displayIndex: Int) -> NormalizedPoint {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return NormalizedPoint(x: cgPoint.x / 1440.0, y: cgPoint.y / 900.0).clamped()
        }
        let primaryHeight = screens[0].frame.height
        let targetScreen = screens[min(max(displayIndex, 0), screens.count - 1)]
        let frame = targetScreen.frame
        let cgOriginX = frame.origin.x
        let cgOriginY = primaryHeight - (frame.origin.y + frame.size.height)
        return NormalizedPoint(
            x: (cgPoint.x - cgOriginX) / max(frame.size.width, 1),
            y: (cgPoint.y - cgOriginY) / max(frame.size.height, 1)
        ).clamped()
    }

    private func easeInOut(_ t: Double) -> Double {
        t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
    }

    /// 可被物理接管毫秒级打断的睡眠函数
    private func sleepCancellable(ms: Int) async throws {
        var remaining = ms
        while remaining > 0 {
            if isCancelled() { throw InputExecutorError.cancelledByUser }
            let slice = min(remaining, 25)
            try? await Task.sleep(nanoseconds: UInt64(slice) * 1_000_000)
            remaining -= slice
        }
        if isCancelled() { throw InputExecutorError.cancelledByUser }
    }

    /// 常见按键名称到 macOS 虚拟键码（kVK_*）映射表
    private func mapKeyNameToKeyCode(_ name: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return,
            "tab": kVK_Tab, "space": kVK_Space,
            "backspace": kVK_Delete, "delete": kVK_Delete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "up": kVK_UpArrow, "down": kVK_DownArrow,
            "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End,
            "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash
        ]
        if let code = map[name] {
            return CGKeyCode(code)
        }
        return nil
    }
}
