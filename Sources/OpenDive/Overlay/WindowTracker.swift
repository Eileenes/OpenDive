// Overlay/WindowTracker.swift
// 目标窗口位置追踪器（对应 Skydive 的 InkTracking.WindowPolling 思路）：
// 仅在存在绑定窗口的标注时按 30Hz 轻量查询 CGWindowList，用户拖动目标窗口时标注同步丝滑跟随

import Foundation
import AppKit
import CoreGraphics

/// 目标窗口快照
struct TrackedWindowInfo {
    var windowID: UInt32
    var ownerPID: Int32
    var ownerName: String
    var normalizedOrigin: NormalizedPoint
    var normalizedRect: NormalizedRect
}

/// 窗口坐标追踪工具
enum WindowTracker {
    /// 获取当前最前方的非 OpenDive 常规窗口（用于将新建标注自动锚定到目标窗口）
    static func frontmostTargetWindow(displayIndex: Int = 0) -> TrackedWindowInfo? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let screenRect = cgBoundsForDisplay(index: displayIndex)
        guard screenRect.width > 0, screenRect.height > 0 else { return nil }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue } // 仅追踪普通应用层窗口
            let pid = (info[kCGWindowOwnerPID as String] as? Int32) ?? 0
            if pid == selfPID || pid == 0 { continue }

            guard let wid = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 120, cgRect.height >= 80 else {
                continue
            }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let nx = Double((cgRect.origin.x - screenRect.origin.x) / screenRect.width)
            let ny = Double((cgRect.origin.y - screenRect.origin.y) / screenRect.height)
            let nw = Double(cgRect.width / screenRect.width)
            let nh = Double(cgRect.height / screenRect.height)

            return TrackedWindowInfo(
                windowID: wid,
                ownerPID: pid,
                ownerName: ownerName,
                normalizedOrigin: NormalizedPoint(x: nx, y: ny),
                normalizedRect: NormalizedRect(x: nx, y: ny, width: nw, height: nh)
            )
        }
        return nil
    }

    /// 批量查询指定 windowID 集合的当前归一化左上角坐标（单次系统调用完成所有追踪）
    static func queryWindowOrigins(windowIDs: Set<UInt32>, displayIndex: Int = 0) -> [UInt32: NormalizedPoint] {
        guard !windowIDs.isEmpty else { return [:] }
        let screenRect = cgBoundsForDisplay(index: displayIndex)
        guard screenRect.width > 0, screenRect.height > 0 else { return [:] }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var result: [UInt32: NormalizedPoint] = [:]
        for info in list {
            guard let wid = info[kCGWindowNumber as String] as? UInt32,
                  windowIDs.contains(wid),
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let nx = Double((cgRect.origin.x - screenRect.origin.x) / screenRect.width)
            let ny = Double((cgRect.origin.y - screenRect.origin.y) / screenRect.height)
            result[wid] = NormalizedPoint(x: nx, y: ny)
        }
        return result
    }

    /// 获取指定显示器在 Quartz 全局坐标系下的边界
    private static func cgBoundsForDisplay(index: Int) -> CGRect {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return CGRect(x: 0, y: 0, width: 1440, height: 900) }
        let primaryHeight = screens[0].frame.height
        let s = screens[min(max(index, 0), screens.count - 1)]
        let f = s.frame
        return CGRect(
            x: f.origin.x,
            y: primaryHeight - (f.origin.y + f.size.height),
            width: f.size.width,
            height: f.size.height
        )
    }
}
