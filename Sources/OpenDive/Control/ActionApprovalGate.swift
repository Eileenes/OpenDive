// Control/ActionApprovalGate.swift
// 高危动作审批门（借鉴 HandoffPassport 范围绑定审批思路）：
// 确定性识别删除文件、危险终端命令、发送消息/邮件、支付授权等高危操作，
// 暂停执行并弹出悬浮确认卡，由用户精准裁决「仅本次批准 / 跳过此步 / 中止任务」

import Foundation
import AppKit
import SwiftUI

/// 高危动作规则评估与交互式审批管理器
@MainActor
final class ActionApprovalGate: ObservableObject {
    @Published private(set) var pendingRequest: ApprovalRequest? = nil

    private var approvalPanel: NSPanel?
    private var continuation: CheckedContinuation<ApprovalDecision, Never>?

    /// 确定性检查一条桌面动作是否命中高危规则；安全动作直接返回 nil 放行
    func evaluateRisk(
        action: DesktopAction,
        frontmostAppName: String,
        frontmostBundleID: String
    ) -> ApprovalRequest? {
        let appDisplay = frontmostAppName.isEmpty ? "当前前台应用" : frontmostAppName
        let bundleLower = frontmostBundleID.lowercased()

        // 1. 高危文本输入：识别破坏性 Shell / SQL / Git 强推等命令
        if action.type == .typeText, let text = action.text {
            let lowered = text.lowercased()
            let destructivePatterns: [(String, String)] = [
                ("rm -rf", "包含递归强制删除命令 (rm -rf)"),
                ("rm -fr", "包含递归强制删除命令 (rm -fr)"),
                ("sudo ", "包含提权执行命令 (sudo)"),
                ("mkfs", "包含磁盘格式化命令 (mkfs)"),
                ("dd if=", "包含底层磁盘写入命令 (dd)"),
                ("chmod -r 777", "包含全局放开权限命令 (chmod 777)"),
                ("git push --force", "包含强制覆盖远程分支操作 (git push --force)"),
                ("git push -f", "包含强制覆盖远程分支操作 (git push -f)"),
                ("drop table", "包含数据库删表语句 (DROP TABLE)"),
                ("drop database", "包含删库语句 (DROP DATABASE)"),
                ("| sh", "包含直接通过管道执行远程脚本 (| sh)"),
                ("| bash", "包含直接通过管道执行远程脚本 (| bash)"),
                ("shutdown", "包含系统关机指令"),
                ("reboot", "包含系统重启指令")
            ]
            for (pattern, reason) in destructivePatterns {
                if lowered.contains(pattern) {
                    return ApprovalRequest(
                        riskLevel: "critical",
                        riskReason: reason,
                        targetApp: appDisplay,
                        actionSummary: "输入文本：\(text.prefix(80))",
                        action: action
                    )
                }
            }
        }

        // 2. 高危快捷键：删除文件、清空废纸篓、通讯软件发送快捷键
        if action.type == .keyCombo, let keys = action.keys {
            let norm = Set(keys.map { $0.lowercased() })
            let hasCmd = norm.contains("cmd") || norm.contains("command")
            let hasShift = norm.contains("shift")
            let hasDelete = norm.contains("backspace") || norm.contains("delete")
            let hasReturn = norm.contains("return") || norm.contains("enter")

            if hasCmd && hasShift && hasDelete {
                return ApprovalRequest(
                    riskLevel: "critical",
                    riskReason: "触发清空废纸篓 / 彻底删除快捷键 (Cmd+Shift+Delete)",
                    targetApp: appDisplay,
                    actionSummary: "快捷键：\(keys.joined(separator: " + "))",
                    action: action
                )
            }
            if hasCmd && hasDelete {
                return ApprovalRequest(
                    riskLevel: "high",
                    riskReason: "触发删除快捷键 (Cmd+Delete)",
                    targetApp: appDisplay,
                    actionSummary: "快捷键：\(keys.joined(separator: " + "))",
                    action: action
                )
            }
            let messagingBundles = ["mail", "wechat", "weixin", "slack", "telegram", "discord", "messages", "feishu", "lark", "dingtalk"]
            if hasCmd && hasReturn && messagingBundles.contains(where: { bundleLower.contains($0) }) {
                return ApprovalRequest(
                    riskLevel: "high",
                    riskReason: "在通讯/邮件应用中触发快捷发送 (Cmd+Return)",
                    targetApp: appDisplay,
                    actionSummary: "快捷键：\(keys.joined(separator: " + "))",
                    action: action
                )
            }
        }

        // 3. 高危语义点击（根据 label 或 text 中的敏感意图关键字触发审批）
        if action.type == .click || action.type == .doubleClick {
            let semantic = "\(action.label ?? "") \(action.text ?? "")".lowercased()
            let sensitiveKeywords: [(String, String)] = [
                ("永久删除", "即将点击「永久删除」高危按钮"),
                ("清空废纸篓", "即将点击「清空废纸篓」按钮"),
                ("删除", "即将点击含「删除」字样的操作"),
                ("delete", "即将点击含 Delete 字样的操作"),
                ("支付", "即将点击支付相关按钮"),
                ("付款", "即将点击付款确认按钮"),
                ("转账", "即将点击转账按钮"),
                ("发送", "即将对外发送消息或邮件"),
                ("send", "即将触发对外发送 (Send)"),
                ("purchase", "即将触发购买操作 (Purchase)"),
                ("pay now", "即将触发立即支付 (Pay Now)")
            ]
            for (kw, reason) in sensitiveKeywords {
                if semantic.contains(kw) {
                    let level = (kw == "支付" || kw == "付款" || kw == "转账" || kw == "永久删除" || kw == "pay now") ? "critical" : "high"
                    return ApprovalRequest(
                        riskLevel: level,
                        riskReason: reason,
                        targetApp: appDisplay,
                        actionSummary: "点击坐标 (\(String(format: "%.2f", action.x ?? 0)), \(String(format: "%.2f", action.y ?? 0))) · \(action.label ?? action.text ?? "")",
                        action: action
                    )
                }
            }
        }

        return nil
    }

    /// 挂起当前执行流并弹出悬浮审批卡片，等待用户明确裁决
    func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        // 如存在尚未处理的旧审批，先安全拒绝
        resolvePending(with: .abortTask)

        pendingRequest = request
        presentPanel(for: request)

        return await withCheckedContinuation { cont in
            self.continuation = cont
        }
    }

    /// 提交用户的审批结果并关闭弹窗
    func resolvePending(with decision: ApprovalDecision) {
        guard let cont = continuation else {
            dismissPanel()
            pendingRequest = nil
            return
        }
        continuation = nil
        pendingRequest = nil
        dismissPanel()
        cont.resume(returning: decision)
    }

    /// 急停或退出时安全取消挂起的审批
    func cancelPending() {
        resolvePending(with: .abortTask)
    }

    private func presentPanel(for request: ApprovalRequest) {
        dismissPanel()

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 225),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true

        let view = ApprovalPanelView(
            request: request,
            onDecision: { [weak self] decision in
                self?.resolvePending(with: decision)
            }
        )
        panel.contentView = NSHostingView(rootView: view)

        // 定位在主屏中上方显眼位置，不遮挡底部悬浮指令条
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let x = vf.origin.x + (vf.width - 470) / 2.0
            let y = vf.origin.y + vf.height - 290
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.approvalPanel = panel
    }

    private func dismissPanel() {
        approvalPanel?.orderOut(nil)
        approvalPanel?.close()
        approvalPanel = nil
    }
}
