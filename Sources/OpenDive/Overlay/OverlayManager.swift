// Overlay/OverlayManager.swift
// 多显示器全屏透明点击穿透标注层（ignoresMouseEvents = true）：
// 支持画框、画圈、指向箭头、步骤文字标签、点击波纹光环、独立 Agent 虚拟光标与自动淡出

import Foundation
import AppKit
import SwiftUI
import Combine

/// Agent 虚拟光标的界面状态
struct AgentCursorState: Equatable {
    var visible: Bool = false
    var point: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5)
    var displayIndex: Int = 0
    var statusText: String = "OpenDive"
    var isClicking: Bool = false
}

/// 驱动 Overlay 渲染的可观测数据仓库
@MainActor
final class OverlayStore: ObservableObject {
    @Published var annotations: [OverlayAnnotation] = []
    @Published var agentCursor: AgentCursorState = AgentCursorState()
    @Published var bannerText: String? = nil
    @Published var bannerAccentHex: String = "#22D3EE"
    @Published var isActiveBorderVisible: Bool = false

    private var cleanupTimer: Timer?
    private var windowTrackTimer: Timer?

    init() {
        // 每 120ms 清理过期标注，实现平滑 TTL 自动淡出
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.purgeExpired()
            }
        }
        // 每 33ms（30Hz）仅在存在窗口锚定标注时同步跟踪目标窗口平移
        windowTrackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAnchoredAnnotations()
            }
        }
    }

    deinit {
        cleanupTimer?.invalidate()
        windowTrackTimer?.invalidate()
    }

    func addAnnotation(_ annotation: OverlayAnnotation) {
        annotations.append(annotation)
        // 控制同屏最大标注数量，避免视觉拥挤
        if annotations.count > 24 {
            annotations.removeFirst(annotations.count - 24)
        }
    }

    func clearAll() {
        annotations.removeAll()
        agentCursor.visible = false
        bannerText = nil
        isActiveBorderVisible = false
    }

    func showBanner(_ text: String, accentHex: String = "#22D3EE", duration: Double = 2.8) {
        bannerText = text
        bannerAccentHex = accentHex
        let token = text
        Task {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            if self.bannerText == token {
                withAnimation(.easeOut(duration: 0.25)) {
                    self.bannerText = nil
                }
            }
        }
    }

    private func purgeExpired() {
        let now = Date()
        let beforeCount = annotations.count
        annotations.removeAll { now.timeIntervalSince($0.createdAt) >= $0.ttlSeconds }
        if annotations.count != beforeCount {
            objectWillChange.send()
        }
    }

    /// 刷新已锚定到目标窗口的标注坐标，实现拖动窗口时标注实时紧跟
    private func refreshAnchoredAnnotations() {
        let anchoredIDs = Set(annotations.compactMap { $0.anchorWindowID })
        guard !anchoredIDs.isEmpty else { return }

        let latestOrigins = WindowTracker.queryWindowOrigins(windowIDs: anchoredIDs, displayIndex: 0)
        guard !latestOrigins.isEmpty else { return }

        var mutated = false
        for i in annotations.indices {
            guard let wid = annotations[i].anchorWindowID,
                  let oldOrigin = annotations[i].anchorWindowOrigin,
                  let newOrigin = latestOrigins[wid] else {
                continue
            }
            let dx = newOrigin.x - oldOrigin.x
            let dy = newOrigin.y - oldOrigin.y
            if abs(dx) < 0.0005 && abs(dy) < 0.0005 { continue }

            if var r = annotations[i].rect {
                r.x += dx
                r.y += dy
                annotations[i].rect = r
            }
            if var p = annotations[i].point {
                p.x += dx
                p.y += dy
                annotations[i].point = p
            }
            if var f = annotations[i].fromPoint {
                f.x += dx
                f.y += dy
                annotations[i].fromPoint = f
            }
            if var t = annotations[i].toPoint {
                t.x += dx
                t.y += dy
                annotations[i].toPoint = t
            }
            annotations[i].anchorWindowOrigin = newOrigin
            mutated = true
        }
        if mutated {
            objectWillChange.send()
        }
    }
}

/// 单个显示器上的透明点击穿透窗口控制器
@MainActor
final class OverlayManager {
    let store = OverlayStore()
    private var windows: [NSPanel] = []

    init() {
        rebuildWindows()
        // 监听显示器热插拔或分辨率变化，自动重建多屏透明画布
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildWindows()
            }
        }
    }

    /// 为所有已连接的显示器重建透明置顶画布窗口
    func rebuildWindows() {
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()

        for (idx, screen) in NSScreen.screens.enumerated() {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.setFrame(screen.frame, display: true)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true // 关键：所有鼠标事件直接穿透到下层目标应用
            panel.level = .screenSaver      // 高于常规与全屏窗口，且不抢占键盘焦点
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false

            let rootView = OverlayCanvasView(store: store, displayIndex: idx)
            let hosting = NSHostingView(rootView: rootView)
            hosting.frame = CGRect(origin: .zero, size: screen.frame.size)
            panel.contentView = hosting
            panel.orderFrontRegardless()
            windows.append(panel)
        }
    }

    @discardableResult
    func addAnnotation(_ annotation: OverlayAnnotation, attachToFrontmostWindow: Bool = false) -> OverlayAnnotation {
        var finalAnnotation = annotation
        if attachToFrontmostWindow,
           finalAnnotation.anchorWindowID == nil,
           let frontWin = WindowTracker.frontmostTargetWindow(displayIndex: finalAnnotation.displayIndex) {
            finalAnnotation.anchorWindowID = frontWin.windowID
            finalAnnotation.anchorWindowOrigin = frontWin.normalizedOrigin
        }
        store.addAnnotation(finalAnnotation)
        return finalAnnotation
    }

    func triggerClickRipple(at point: NormalizedPoint, displayIndex: Int = 0, label: String? = nil) {
        let ripple = OverlayAnnotation(
            kind: .ripple,
            point: point,
            radius: 0.028,
            text: label,
            colorHex: "#38BDF8",
            ttlSeconds: 1.1,
            displayIndex: displayIndex
        )
        store.addAnnotation(ripple)
    }

    func updateAgentCursor(visible: Bool, point: NormalizedPoint? = nil, displayIndex: Int = 0, statusText: String? = nil, isClicking: Bool = false) {
        var next = store.agentCursor
        next.visible = visible
        if let point { next.point = point }
        next.displayIndex = displayIndex
        if let statusText { next.statusText = statusText }
        next.isClicking = isClicking
        store.agentCursor = next
    }

    func setActiveBorder(_ active: Bool) {
        withAnimation(.easeInOut(duration: 0.25)) {
            store.isActiveBorderVisible = active
        }
    }

    func showBanner(_ text: String, accentHex: String = "#22D3EE", duration: Double = 2.6) {
        store.showBanner(text, accentHex: accentHex, duration: duration)
    }

    func clearAll() {
        store.clearAll()
    }
}

/// Overlay 全屏画布视图（由 TimelineView 驱动流畅呼吸、波纹与渐隐动画）
private struct OverlayCanvasView: View {
    @ObservedObject var store: OverlayStore
    let displayIndex: Int

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let now = timeline.date
            GeometryReader { geo in
                let size = geo.size
                ZStack(alignment: .top) {
                    // 1. 执行期微弱青色呼吸边框，提示用户 AI 正在协作（随时动鼠标或双 Esc 接管）
                    if store.isActiveBorderVisible && displayIndex == 0 {
                        let pulse = 0.45 + 0.35 * sin(now.timeIntervalSinceReferenceDate * 3.5)
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color(hex: "#22D3EE").opacity(pulse), Color(hex: "#818CF8").opacity(pulse)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3.5
                            )
                            .padding(2)
                    }

                    // 2. 矢量手绘风标注图层（框、圈、箭头、点击波纹）
                    Canvas { ctx, canvasSize in
                        let items = store.annotations.filter { $0.displayIndex == displayIndex }
                        for item in items {
                            let age = now.timeIntervalSince(item.createdAt)
                            let remaining = max(0.0, item.ttlSeconds - age)
                            let fadeIn = min(1.0, age / 0.16)
                            let fadeOut = min(1.0, remaining / 0.35)
                            let alpha = max(0.0, min(fadeIn, fadeOut))
                            let strokeColor = Color(hex: item.colorHex ?? "#22D3EE").opacity(alpha)

                            switch item.kind {
                            case .box:
                                if let r = item.rect {
                                    let cgRect = CGRect(
                                        x: r.x * canvasSize.width,
                                        y: r.y * canvasSize.height,
                                        width: r.width * canvasSize.width,
                                        height: r.height * canvasSize.height
                                    )
                                    let drawProgress = min(1.0, age / 0.24)
                                    let rounded = Path(roundedRect: cgRect, cornerRadius: 10)
                                    let animatedStroke = rounded.trimmedPath(from: 0, to: drawProgress)
                                    ctx.fill(rounded, with: .color(Color(hex: item.colorHex ?? "#22D3EE").opacity(alpha * 0.12 * drawProgress)))
                                    ctx.stroke(animatedStroke, with: .color(strokeColor), style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round))
                                }

                            case .circle:
                                let center: CGPoint
                                let radiusPx: CGFloat
                                if let r = item.rect {
                                    center = CGPoint(
                                        x: (r.x + r.width / 2.0) * canvasSize.width,
                                        y: (r.y + r.height / 2.0) * canvasSize.height
                                    )
                                    radiusPx = max(r.width * canvasSize.width, r.height * canvasSize.height) / 2.0
                                } else if let p = item.point {
                                    center = CGPoint(x: p.x * canvasSize.width, y: p.y * canvasSize.height)
                                    radiusPx = CGFloat(item.radius ?? 0.032) * canvasSize.width
                                } else {
                                    continue
                                }
                                let drawProgress = min(1.0, age / 0.28)
                                var arc = Path()
                                arc.addArc(
                                    center: center,
                                    radius: radiusPx,
                                    startAngle: .degrees(-90),
                                    endAngle: .degrees(-90 + 360 * drawProgress),
                                    clockwise: false
                                )
                                ctx.stroke(arc, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
                                let outer = Path(ellipseIn: CGRect(x: center.x - radiusPx - 5, y: center.y - radiusPx - 5, width: (radiusPx + 5) * 2, height: (radiusPx + 5) * 2))
                                ctx.stroke(outer, with: .color(strokeColor.opacity(0.35)), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))

                            case .arrow:
                                guard let f = item.fromPoint, let t = item.toPoint else { continue }
                                let p0 = CGPoint(x: f.x * canvasSize.width, y: f.y * canvasSize.height)
                                let p2 = CGPoint(x: t.x * canvasSize.width, y: t.y * canvasSize.height)
                                // 二次贝塞尔轻弧线，呈现手绘指引质感
                                let mid = CGPoint(
                                    x: (p0.x + p2.x) / 2.0,
                                    y: (p0.y + p2.y) / 2.0 - 38.0
                                )
                                var linePath = Path()
                                linePath.move(to: p0)
                                linePath.addQuadCurve(to: p2, control: mid)
                                let arrowProgress = min(1.0, age / 0.28)
                                let animatedArrow = linePath.trimmedPath(from: 0, to: arrowProgress)
                                ctx.stroke(animatedArrow, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))

                                // 箭头主体画到末端后平滑显现箭头尖端
                                if arrowProgress > 0.72 {
                                    let angle = atan2(p2.y - mid.y, p2.x - mid.x)
                                    let headLen: CGFloat = 15
                                    let spread: CGFloat = 0.45
                                    var head = Path()
                                    head.move(to: p2)
                                    head.addLine(to: CGPoint(x: p2.x - headLen * cos(angle - spread), y: p2.y - headLen * sin(angle - spread)))
                                    head.move(to: p2)
                                    head.addLine(to: CGPoint(x: p2.x - headLen * cos(angle + spread), y: p2.y - headLen * sin(angle + spread)))
                                    ctx.stroke(head, with: .color(strokeColor), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
                                }

                            case .ripple:
                                guard let p = item.point else { continue }
                                let center = CGPoint(x: p.x * canvasSize.width, y: p.y * canvasSize.height)
                                let progress = min(1.0, age / max(item.ttlSeconds, 0.3))
                                let r1 = CGFloat(8.0 + progress * 44.0)
                                let r2 = CGFloat(4.0 + progress * 24.0)
                                let ring1 = Path(ellipseIn: CGRect(x: center.x - r1, y: center.y - r1, width: r1 * 2, height: r1 * 2))
                                let ring2 = Path(ellipseIn: CGRect(x: center.x - r2, y: center.y - r2, width: r2 * 2, height: r2 * 2))
                                ctx.stroke(ring1, with: .color(strokeColor.opacity((1.0 - progress) * 0.95)), lineWidth: 3.0)
                                ctx.fill(ring2, with: .color(strokeColor.opacity((1.0 - progress) * 0.25)))

                            case .label:
                                break
                            }
                        }
                    }

                    // 3. 悬浮文字步骤标签层
                    ForEach(store.annotations.filter { $0.displayIndex == displayIndex && ($0.text?.isEmpty == false) }) { item in
                        let age = now.timeIntervalSince(item.createdAt)
                        let remaining = max(0.0, item.ttlSeconds - age)
                        let alpha = max(0.0, min(min(1.0, age / 0.16), min(1.0, remaining / 0.35)))
                        let anchor = labelPosition(for: item, in: size)

                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(hex: item.colorHex ?? "#22D3EE"))
                                .frame(width: 7, height: 7)
                            Text(item.text ?? "")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.78))
                                .overlay(
                                    Capsule().strokeBorder(Color(hex: item.colorHex ?? "#22D3EE").opacity(0.65), lineWidth: 1)
                                )
                        )
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .position(anchor)
                        .opacity(alpha)
                    }

                    // 4. 独立 Agent 虚拟光标（青色发光箭头 + 状态胶囊）
                    if store.agentCursor.visible && store.agentCursor.displayIndex == displayIndex {
                        let pt = CGPoint(
                            x: store.agentCursor.point.x * size.width,
                            y: store.agentCursor.point.y * size.height
                        )
                        AgentVirtualCursorView(
                            statusText: store.agentCursor.statusText,
                            isClicking: store.agentCursor.isClicking
                        )
                        .position(x: pt.x + 28, y: pt.y + 18)
                    }

                    // 5. 顶部状态横幅（例如接管中断提示、演示状态提示）
                    if displayIndex == 0, let banner = store.bannerText {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Color(hex: store.bannerAccentHex))
                                .frame(width: 8, height: 8)
                            Text(banner)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.84))
                                .overlay(Capsule().strokeBorder(Color(hex: store.bannerAccentHex).opacity(0.75), lineWidth: 1.2))
                        )
                        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                        .padding(.top, 46)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
        }
        .ignoresSafeArea()
    }

    private func labelPosition(for item: OverlayAnnotation, in size: CGSize) -> CGPoint {
        var raw: CGPoint
        if let r = item.rect {
            raw = CGPoint(x: (r.x + r.width / 2.0) * size.width, y: max(36, r.y * size.height - 22))
        } else if let t = item.toPoint {
            raw = CGPoint(x: t.x * size.width, y: max(36, t.y * size.height - 26))
        } else if let p = item.point {
            raw = CGPoint(x: p.x * size.width, y: max(36, p.y * size.height - 28))
        } else {
            raw = CGPoint(x: size.width / 2.0, y: 80)
        }
        raw.x = min(max(raw.x, 90), size.width - 90)
        raw.y = min(max(raw.y, 34), size.height - 34)
        return raw
    }
}

/// 独立的 Agent 虚拟光标视图
private struct AgentVirtualCursorView: View {
    let statusText: String
    let isClicking: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(isClicking ? Color(hex: "#F59E0B") : Color(hex: "#22D3EE"))
                .shadow(color: Color(hex: "#22D3EE").opacity(0.8), radius: isClicking ? 10 : 5)
                .scaleEffect(isClicking ? 0.88 : 1.0)

            Text(statusText)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color(hex: "#0F172A").opacity(0.88))
                        .overlay(Capsule().strokeBorder(Color(hex: "#22D3EE"), lineWidth: 1))
                )
                .offset(y: 12)
        }
    }
}

/// Color 十六进制扩展工具
extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.13; g = 0.83; b = 0.93
        }
        self.init(red: r, green: g, blue: b)
    }
}
