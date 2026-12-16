// Control/HelperAgentManager.swift
// 管理内嵌沙盒热键守护进程（OpenDiveHelper.plist）的注册、状态查询与停用（基于 macOS ServiceManagement）

import Foundation
import ServiceManagement

/// 独立沙盒 LaunchAgent 守护进程管理器
@MainActor
final class HelperAgentManager: ObservableObject {
    static let shared = HelperAgentManager()
    static let toggleNotificationName = Notification.Name("local.eileenes.opendive.toggleComposer")

    @Published private(set) var statusDescription: String = "未启用"
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var lastError: String? = nil

    private let plistName = "OpenDiveHelper.plist"

    private init() {
        refreshStatus()
    }

    /// 刷新当前 LaunchAgent 注册状态
    func refreshStatus() {
        let service = SMAppService.agent(plistName: plistName)
        switch service.status {
        case .enabled:
            isEnabled = true
            statusDescription = "已启用（沙盒常驻后台）"
        case .requiresApproval:
            isEnabled = false
            statusDescription = "需在「系统设置 → 登录项」中批准"
        case .notFound:
            isEnabled = false
            statusDescription = "仅打包后的 OpenDive.app 支持注册"
        case .notRegistered:
            isEnabled = false
            statusDescription = "未注册"
        @unknown default:
            isEnabled = false
            statusDescription = "未知状态"
        }
    }

    /// 开启或关闭沙盒常驻热键 Helper
    func setEnabled(_ enable: Bool) {
        let service = SMAppService.agent(plistName: plistName)
        lastError = nil
        do {
            if enable {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            lastError = "切换沙盒守护进程失败：\(error.localizedDescription)"
        }
        refreshStatus()
    }
}
