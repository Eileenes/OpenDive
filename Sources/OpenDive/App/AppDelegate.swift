// App/AppDelegate.swift
// macOS 原生应用入口控制器：
// 管理菜单栏常驻图标、无边框毛玻璃悬浮指令窗、BYOK 设置窗口、Carbon 全局热键以及本地 IPC 服务

import Foundation
import AppKit
import SwiftUI

/// 支持无边框状态接收键盘输入的悬浮面板子类
final class FloatingComposerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var composerPanel: FloatingComposerPanel?
    private var settingsWindow: NSWindow?

    private var coordinator: OpenDiveCoordinator!
    private var hotKeyManager: GlobalHotKeyManager!
    private var ipcServer: LocalIPCServer!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 以菜单栏配件模式运行，不强占 Dock 栏（随时可用 Option + Space 呼出）
        NSApp.setActivationPolicy(.accessory)

        coordinator = OpenDiveCoordinator()

        // 启动本地 Unix Domain Socket IPC 服务，供 `OpenDive --mcp` 复用本机权限与实时流
        ipcServer = LocalIPCServer(
            socketPath: AppSettings.shared.ipcSocketPath,
            coordinator: coordinator
        )
        ipcServer.start()

        setupMenuBar()
        setupComposerPanel()
        setupGlobalHotKeys()

        // 监听来自独立沙盒热键 Helper（OpenDiveHelper.app）的唤醒切换通知
        DistributedNotificationCenter.default().addObserver(
            forName: HelperAgentManager.toggleNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.toggleComposer()
            }
        }

        // 首次启动直接显示悬浮指令条，方便立即体验
        showComposer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager?.unregisterAll()
        ipcServer?.stop()
        coordinator?.voiceEngine.stopVoiceSession()
        coordinator?.stopAndReset(reason: "应用退出")
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "OpenDive")
            button.toolTip = "OpenDive · 实时桌面助手（Option + Space）"
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "显示 / 隐藏指令条 (⌥Space)", action: #selector(toggleComposer), keyEquivalent: "")
        menu.addItem(withTitle: "开启 / 关闭全双工实时语音", action: #selector(toggleVoiceFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "运行零 Key 全功能闭环演示", action: #selector(runDemoFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "体验高危动作审批弹窗（安全模拟）", action: #selector(runApprovalDemoFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "急停当前任务 (⌃⌥Esc)", action: #selector(emergencyStopFromMenu), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "清除所有屏幕标注", action: #selector(clearOverlayFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "设置 / 历史回放 / 原生 MCP…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "退出 OpenDive", action: #selector(quitApp), keyEquivalent: "q")
        item.menu = menu
        self.statusItem = item
    }

    private func setupComposerPanel() {
        let panel = FloatingComposerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        let root = FloatingComposerView(
            coordinator: coordinator,
            captureEngine: coordinator.captureEngine,
            voiceEngine: coordinator.voiceEngine,
            settings: coordinator.settings,
            onOpenSettings: { [weak self] in self?.openSettingsWindow() },
            onHide: { [weak self] in self?.composerPanel?.orderOut(nil) }
        )
        let hosting = NSHostingView(rootView: root)
        panel.contentView = hosting
        self.composerPanel = panel
        positionComposerCenterBottom()
    }

    private func setupGlobalHotKeys() {
        hotKeyManager = GlobalHotKeyManager()
        hotKeyManager.onToggleComposer = { [weak self] in
            self?.toggleComposer()
        }
        hotKeyManager.onEmergencyStop = { [weak self] in
            self?.coordinator.stopAndReset(reason: "全局快捷键急停")
        }
        hotKeyManager.registerDefaults()
    }

    private func positionComposerCenterBottom() {
        guard let panel = composerPanel, let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let size = panel.frame.size
        let x = vf.origin.x + (vf.width - size.width) / 2.0
        let y = vf.origin.y + 84.0
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func showComposer() {
        guard let panel = composerPanel else { return }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleComposer() {
        guard let panel = composerPanel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            showComposer()
        }
    }

    @objc private func runDemoFromMenu() {
        showComposer()
        coordinator.runInteractiveDemo()
    }

    @objc private func toggleVoiceFromMenu() {
        showComposer()
        coordinator.toggleVoiceMode()
    }

    @objc private func runApprovalDemoFromMenu() {
        coordinator.runApprovalGateSelfTest()
    }

    @objc private func emergencyStopFromMenu() {
        coordinator.stopAndReset(reason: "菜单急停")
    }

    @objc private func clearOverlayFromMenu() {
        coordinator.overlayManager.clearAll()
    }

    @objc private func openSettingsWindow() {
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(settings: coordinator.settings, coordinator: coordinator)
        let hosting = NSHostingView(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 470),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OpenDive 设置（BYOK / 权限 / 历史回放 / MCP）"
        win.contentView = hosting
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = win
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
