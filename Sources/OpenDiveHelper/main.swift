// Sources/OpenDiveHelper/main.swift
// 独立沙盒常驻热键守护进程（对应 SkydiveHelper.app 架构）：
// 开启 App Sandbox，仅监听 Option + Space 全局热键，主程序未启动时秒拉起 OpenDive.app，已启动时发送唤醒切换信号

import Foundation
import AppKit
import Carbon.HIToolbox

/// 沙盒热键守护控制器
final class HelperHotKeyDaemon: NSObject, NSApplicationDelegate {
    private let mainBundleID = "local.eileenes.opendive"
    private let toggleNotificationName = Notification.Name("local.eileenes.opendive.toggleComposer")

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
        registerToggleHotKey()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
        if let h = eventHandlerRef { RemoveEventHandler(h) }
    }

    private func registerToggleHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, _, userData in
            guard let userData else { return noErr }
            let daemon = Unmanaged<HelperHotKeyDaemon>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                daemon.handleHotKeyPressed()
            }
            return noErr
        }

        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, selfPtr, &eventHandlerRef)

        // 注册 Option + Space 作为全局唤醒热键
        let hkID = EventHotKeyID(signature: OSType(0x4F44_484B), id: 1)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func handleHotKeyPressed() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: mainBundleID)
        if let mainApp = running.first {
            // 主程序已在运行：通过分布式通知切换悬浮窗显隐
            DistributedNotificationCenter.default().postNotificationName(
                toggleNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            mainApp.activate(options: [])
            return
        }

        // 主程序尚未启动：由自身路径向上回溯找到宿主 OpenDive.app 并秒拉起
        // 路径结构：OpenDive.app/Contents/SharedSupport/OpenDiveHelper.app
        let helperBundleURL = Bundle.main.bundleURL
        let hostAppURL = helperBundleURL
            .deletingLastPathComponent() // SharedSupport
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // OpenDive.app

        guard FileManager.default.fileExists(atPath: hostAppURL.path) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: hostAppURL, configuration: config) { _, _ in }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let daemon = HelperHotKeyDaemon()
    app.delegate = daemon
    app.run()
}
