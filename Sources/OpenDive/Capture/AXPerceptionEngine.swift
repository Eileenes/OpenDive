// Capture/AXPerceptionEngine.swift
// 独立后台线程运行的 macOS 无障碍（Accessibility）感知引擎：
// 负责提取前台应用紧凑控件树、计算前后版本增量 Diff（受行数预算控制）以及检测安全密码框

import Foundation
import AppKit
import ApplicationServices

/// 后台增量无障碍感知引擎（所有内部状态严格串行于 axQueue）
final class AXPerceptionEngine: @unchecked Sendable {
    private let axQueue = DispatchQueue(label: "com.opendive.ax.perception", qos: .userInitiated)
    private var revisionCounter: UInt64 = 0
    private var lastLines: [String] = []
    private var lastBundleID: String = ""
    private var lastNonSelfApp: NSRunningApplication?

    /// 检查是否已获得辅助功能（Accessibility）权限
    static func hasPermission() -> Bool {
        AXIsProcessTrusted()
    }

    /// 弹窗引导用户授予辅助功能权限
    static func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// 异步采集当前前台应用（自动跳过 OpenDive 自身）的无障碍快照与增量变更
    func captureSnapshot(maxNodes: Int = 75, maxDepth: Int = 5, lineBudget: Int = 55) async -> AXPerceptionSnapshot {
        await withCheckedContinuation { continuation in
            axQueue.async {
                let snapshot = self.captureSync(maxNodes: maxNodes, maxDepth: maxDepth, lineBudget: lineBudget)
                continuation.resume(returning: snapshot)
            }
        }
    }

    /// 快速同步检测当前系统焦点是否位于安全密码输入框（用于防误输入与隐私保护）
    func isSecureInputFocused() -> Bool {
        guard Self.hasPermission() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
        guard err == .success, let focused = focusedObj else { return false }
        let element = focused as! AXUIElement
        let role = copyStringAttr(element, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttr(element, kAXSubroleAttribute) ?? ""
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    private func captureSync(maxNodes: Int, maxDepth: Int, lineBudget: Int) -> AXPerceptionSnapshot {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        let targetApp: NSRunningApplication?
        if let front, front.processIdentifier != selfPID {
            lastNonSelfApp = front
            targetApp = front
        } else {
            targetApp = lastNonSelfApp ?? front
        }

        let appName = targetApp?.localizedName ?? "Unknown"
        let bundleID = targetApp?.bundleIdentifier ?? ""
        let pid = targetApp?.processIdentifier ?? 0
        let now = Date().timeIntervalSince1970

        guard Self.hasPermission(), pid > 0 else {
            revisionCounter += 1
            return AXPerceptionSnapshot(
                revision: revisionCounter,
                timestamp: now,
                frontmostAppName: appName,
                frontmostBundleID: bundleID,
                frontmostPID: pid,
                hasSecureInputFocus: false,
                compactText: "(未授予辅助功能权限，仅使用纯视觉感知)",
                diffText: "",
                nodeCount: 0
            )
        }

        let screenBounds = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let appElement = AXUIElementCreateApplication(pid)
        let secureFocused = isSecureInputFocused()

        // 优先从焦点窗口遍历，避免遍历无关后台窗口浪费预算
        var rootElement: AXUIElement = appElement
        var focusedWindowObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowObj) == .success,
           let winObj = focusedWindowObj {
            rootElement = (winObj as! AXUIElement)
        }

        var collectedLines: [String] = []
        var visitedCount = 0
        traverse(
            element: rootElement,
            depth: 0,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            screenBounds: screenBounds,
            visitedCount: &visitedCount,
            lines: &collectedLines
        )

        if collectedLines.count > lineBudget {
            collectedLines = Array(collectedLines.prefix(lineBudget))
            collectedLines.append("... (已触发行数预算截断，共扫描 \(visitedCount) 个节点)")
        }

        // 计算与上一版本的增量 Diff（切换应用时视为全量刷新）
        let diffLines: [String]
        if bundleID != lastBundleID || lastLines.isEmpty {
            diffLines = []
        } else {
            diffLines = computeCompactDiff(oldLines: lastLines, newLines: collectedLines, budget: 35)
        }

        revisionCounter += 1
        lastLines = collectedLines
        lastBundleID = bundleID

        return AXPerceptionSnapshot(
            revision: revisionCounter,
            timestamp: now,
            frontmostAppName: appName,
            frontmostBundleID: bundleID,
            frontmostPID: pid,
            hasSecureInputFocus: secureFocused,
            compactText: collectedLines.joined(separator: "\n"),
            diffText: diffLines.joined(separator: "\n"),
            nodeCount: visitedCount
        )
    }

    /// 深度受限的控件树遍历，仅提取对交互有价值的语义节点
    private func traverse(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        screenBounds: CGRect,
        visitedCount: inout Int,
        lines: inout [String]
    ) {
        guard depth <= maxDepth, visitedCount < maxNodes else { return }

        let role = copyStringAttr(element, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttr(element, kAXSubroleAttribute) ?? ""
        let title = copyStringAttr(element, kAXTitleAttribute) ?? copyStringAttr(element, kAXDescriptionAttribute) ?? ""
        let isSecure = (role == "AXSecureTextField" || subrole == "AXSecureTextField")

        // 严禁读取密码框明文内容，避免隐私泄露
        let rawValue: String
        if isSecure {
            rawValue = "[密码框-已脱敏]"
        } else {
            let v = copyStringAttr(element, kAXValueAttribute) ?? ""
            rawValue = v.count > 48 ? String(v.prefix(48)) + "…" : v
        }

        let interactiveRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField",
            "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXLink",
            "AXMenuItem", "AXTab", "AXSlider", "AXComboBox", "AXStaticText"
        ]

        if interactiveRoles.contains(role) && (!title.isEmpty || !rawValue.isEmpty || isSecure) {
            visitedCount += 1
            let indent = String(repeating: " ", count: min(depth, 4))
            var parts: [String] = ["\(indent)[\(role)]"]
            if !title.isEmpty { parts.append("\"\(title.prefix(40))\"") }
            if !rawValue.isEmpty && rawValue != title { parts.append("val=\"\(rawValue)\"") }
            if let rect = copyNormalizedFrame(element, screenBounds: screenBounds) {
                let cx = rect.x + rect.width / 2.0
                let cy = rect.y + rect.height / 2.0
                parts.append(String(format: "@(%.3f,%.3f)", cx, cy))
            }
            lines.append(parts.joined(separator: " "))
        }

        // 获取子节点继续递归
        var childrenObj: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenObj)
        guard err == .success, let children = childrenObj as? [AXUIElement] else { return }

        for child in children.prefix(40) {
            if visitedCount >= maxNodes { break }
            traverse(
                element: child,
                depth: depth + 1,
                maxDepth: maxDepth,
                maxNodes: maxNodes,
                screenBounds: screenBounds,
                visitedCount: &visitedCount,
                lines: &lines
            )
        }
    }

    /// 计算两版紧凑控件树的行级增量变更
    private func computeCompactDiff(oldLines: [String], newLines: [String], budget: Int) -> [String] {
        let oldSet = Set(oldLines)
        let newSet = Set(newLines)
        var changes: [String] = []
        for line in newLines where !oldSet.contains(line) {
            changes.append("+ \(line)")
            if changes.count >= budget { break }
        }
        for line in oldLines where !newSet.contains(line) {
            changes.append("- \(line)")
            if changes.count >= budget { break }
        }
        return changes
    }

    private func copyStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        if let str = value as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func copyNormalizedFrame(_ element: AXUIElement, screenBounds: CGRect) -> NormalizedRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posAX = posVal, let sizeAX = sizeVal else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posAX as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeAX as! AXValue, .cgSize, &size)
        guard screenBounds.width > 0, screenBounds.height > 0, size.width > 0, size.height > 0 else { return nil }

        return NormalizedRect(
            x: Double(point.x) / Double(screenBounds.width),
            y: Double(point.y) / Double(screenBounds.height),
            width: Double(size.width) / Double(screenBounds.width),
            height: Double(size.height) / Double(screenBounds.height)
        )
    }
}
