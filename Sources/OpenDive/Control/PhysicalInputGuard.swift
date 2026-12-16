// Control/PhysicalInputGuard.swift
// 全局 CGEventTap 毫秒级人在环路接管守卫：
// 给程序合成的 CGEvent 打上 MAGIC_TAG 标识；执行期间一旦检测到物理鼠标移动超阈值、物理点击或双击 Esc，毫秒级中断并交还控制权

import Foundation
import CoreGraphics
import Carbon.HIToolbox

/// 物理输入接管守卫
final class PhysicalInputGuard {
    /// 用于标记 OpenDive 自身合成 CGEvent 的魔数（ASCII "ODV1"）
    static let syntheticEventMagicTag: Int64 = 0x4F44_5631

    /// 触发物理接管时的即时回调
    var onPhysicalTakeover: ((String) -> Void)?

    /// 物理鼠标移动触发接管的像素阈值
    var movementThresholdPx: Double = 22.0

    private let lock = NSLock()
    private var armed: Bool = false
    private var lastAgentPoint: CGPoint?
    private var accumulatedMoveDistance: Double = 0.0
    private var lastPhysicalPoint: CGPoint?
    private var lastEscTimestamp: TimeInterval = 0.0

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?

    /// 启动全局只读事件监听（不会阻塞或拖慢系统正常鼠标键盘响应）
    func start() {
        guard eventTap == nil else { return }

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "com.opendive.physical-input-guard"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()
    }

    /// 停止监听并释放资源
    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    /// 启用/关闭执行期接管监测武装
    func setArmed(_ isArmed: Bool, thresholdPx: Double = 22.0) {
        lock.lock()
        armed = isArmed
        movementThresholdPx = thresholdPx
        accumulatedMoveDistance = 0.0
        lastPhysicalPoint = nil
        if !isArmed {
            lastAgentPoint = nil
        }
        lock.unlock()
    }

    /// 告知守卫：程序刚把光标移动到某坐标（辅助排除合成事件余波）
    func recordAgentCursorPosition(_ point: CGPoint) {
        lock.lock()
        lastAgentPoint = point
        lock.unlock()
    }

    private func runEventTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let guardObj = Unmanaged<PhysicalInputGuard>.fromOpaque(refcon).takeUnretainedValue()
            guardObj.handleEvent(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            fputs("[OpenDive] 无法创建 CGEventTap（通常因未授予辅助功能权限），物理鼠标接管暂未就绪。\n", stderr)
            return
        }

        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        let runLoop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        // 系统超时暂停 Tap 时自动恢复
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // 放行 OpenDive 自己合成的键鼠事件
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMagicTag {
            return
        }

        // 1. 任何时候双击 Esc（0.6 秒内）都触发紧急接管
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_Escape) {
                let now = Date().timeIntervalSince1970
                lock.lock()
                let isArmed = armed
                let delta = now - lastEscTimestamp
                lastEscTimestamp = now
                lock.unlock()

                if isArmed && delta <= 0.65 {
                    triggerTakeover(reason: "双击 Esc 急停接管")
                }
                return
            }
        }

        lock.lock()
        let isArmed = armed
        let threshold = movementThresholdPx
        let agentPt = lastAgentPoint
        lock.unlock()

        guard isArmed else { return }

        // 2. 物理鼠标点击直接立刻接管
        if type == .leftMouseDown || type == .rightMouseDown {
            triggerTakeover(reason: "检测到物理鼠标点击，已交还控制权")
            return
        }

        // 3. 物理鼠标移动超过阈值（抗桌面轻微震动）立刻接管
        if type == .mouseMoved || type == .leftMouseDragged {
            let loc = event.location
            // 如果非常贴近刚刚合成的光标落点，跳过避免系统事件队列抖动误报
            if let agentPt {
                let distToAgent = hypot(Double(loc.x - agentPt.x), Double(loc.y - agentPt.y))
                if distToAgent < 4.0 {
                    return
                }
            }

            lock.lock()
            if let prev = lastPhysicalPoint {
                let step = hypot(Double(loc.x - prev.x), Double(loc.y - prev.y))
                // 过滤单次瞬移噪点，只累加连续物理滑移
                if step < 260.0 {
                    accumulatedMoveDistance += step
                }
            }
            lastPhysicalPoint = loc
            let total = accumulatedMoveDistance
            lock.unlock()

            if total >= threshold {
                triggerTakeover(reason: "检测到物理鼠标移动，已毫秒级交还控制权")
            }
        }
    }

    private func triggerTakeover(reason: String) {
        lock.lock()
        guard armed else {
            lock.unlock()
            return
        }
        // 触发一次后立即解除武装，防止重复派发
        armed = false
        accumulatedMoveDistance = 0.0
        lastPhysicalPoint = nil
        lock.unlock()

        let cb = onPhysicalTakeover
        DispatchQueue.main.async {
            cb?(reason)
        }
    }
}
