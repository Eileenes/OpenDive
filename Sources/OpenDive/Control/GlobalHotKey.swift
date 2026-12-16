// Control/GlobalHotKey.swift
// 基于 Carbon RegisterEventHotKey 的系统级全局热键管理器：
// 默认注册 Option + Space 唤起/收起悬浮指令条，无需主程序前台即可响应

import Foundation
import Carbon.HIToolbox

/// 全局快捷键封装
final class GlobalHotKeyManager {
    private var eventHandlerRef: EventHandlerRef?
    private var toggleHotKeyRef: EventHotKeyRef?
    private var stopHotKeyRef: EventHotKeyRef?

    var onToggleComposer: (() -> Void)?
    var onEmergencyStop: (() -> Void)?

    /// 注册默认快捷键：Option + Space（呼出指令条）与 Control + Option + Escape（急停）
    func registerDefaults() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let handler: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return noErr }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            guard status == noErr else { return status }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                if hkID.id == 1 {
                    manager.onToggleComposer?()
                } else if hkID.id == 2 {
                    manager.onEmergencyStop?()
                }
            }
            return noErr
        }

        InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, selfPtr, &eventHandlerRef)

        // ID 1: Option + Space（呼出/收起悬浮 Composer）
        let toggleID = EventHotKeyID(signature: OSType(0x4F44_564B), id: 1)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            toggleID,
            GetApplicationEventTarget(),
            0,
            &toggleHotKeyRef
        )

        // ID 2: Control + Option + Escape（全局强制急停）
        let stopID = EventHotKeyID(signature: OSType(0x4F44_564B), id: 2)
        RegisterEventHotKey(
            UInt32(kVK_Escape),
            UInt32(controlKey | optionKey),
            stopID,
            GetApplicationEventTarget(),
            0,
            &stopHotKeyRef
        )
    }

    func unregisterAll() {
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = stopHotKeyRef { UnregisterEventHotKey(ref) }
        if let h = eventHandlerRef { RemoveEventHandler(h) }
        toggleHotKeyRef = nil
        stopHotKeyRef = nil
        eventHandlerRef = nil
    }

    deinit {
        unregisterAll()
    }
}
