// Capture/ScreenCaptureEngine.swift
// 基于 ScreenCaptureKit (SCStream) 的低延迟实时画面捕获引擎：
// 支持自动排除自身浮窗与 Overlay、端侧隐私应用排除、轻量像素帧差计算与 FrameFence 帧同步栅栏

import Foundation
import AppKit
import ScreenCaptureKit
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// 画面采集错误定义
enum ScreenCaptureEngineError: LocalizedError {
    case permissionDenied
    case noDisplayFound
    case noFrameAvailable
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得 macOS 屏幕录制权限，请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 OpenDive。"
        case .noDisplayFound:
            return "未检测到可用的显示器。"
        case .noFrameAvailable:
            return "实时画面流尚未产出有效帧，请稍候重试。"
        case .encodingFailed:
            return "屏幕帧 JPEG 编码失败。"
        }
    }
}

/// 实时屏幕流引擎
final class ScreenCaptureEngine: NSObject, ObservableObject {
    @Published private(set) var isStreaming: Bool = false
    @Published private(set) var latestFrameID: UInt64 = 0
    @Published private(set) var latestChangeScore: Double = 0.0
    @Published private(set) var lastErrorMessage: String?

    private let sampleQueue = DispatchQueue(label: "com.opendive.capture.samples", qos: .userInteractive)
    private let stateLock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var latestCGImage: CGImage?
    private var latestMeta: CapturedFrame?
    private var previousLumaGrid: [UInt8]?
    private var currentDisplayIndex: Int = 0
    private var currentLogicalSize: CGSize = NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
    private var currentScaleFactor: Double = Double(NSScreen.main?.backingScaleFactor ?? 2.0)

    /// 检查当前是否具备屏幕录制权限（不会主动弹窗）
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 触发系统屏幕录制权限请求
    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 启动 ScreenCaptureKit 实时流（自动排除本 App 窗口及用户指定的隐私应用）
    func startStreaming(displayIndex: Int = 0, settings: PersistedSettings) async throws {
        guard Self.hasPermission() else {
            Self.requestPermission()
            await MainActor.run {
                self.lastErrorMessage = ScreenCaptureEngineError.permissionDenied.localizedDescription
            }
            throw ScreenCaptureEngineError.permissionDenied
        }

        // 先停止旧流，避免重复占用
        await stopStreaming()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw ScreenCaptureEngineError.noDisplayFound
        }

        let safeIndex = min(max(displayIndex, 0), content.displays.count - 1)
        let targetDisplay = content.displays[safeIndex]
        self.currentDisplayIndex = safeIndex

        // 匹配对应的 NSScreen 获取准确逻辑分辨率与 Retina 缩放比
        if let screen = NSScreen.screens.first(where: { screen in
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return num?.uint32Value == targetDisplay.displayID
        }) ?? NSScreen.main {
            currentLogicalSize = screen.frame.size
            currentScaleFactor = Double(screen.backingScaleFactor)
        } else {
            currentLogicalSize = CGSize(width: targetDisplay.width, height: targetDisplay.height)
            currentScaleFactor = 2.0
        }

        // 构造排除列表：始终排除 OpenDive 自身进程（悬浮窗与透明 Overlay 不污染画面流）+ 用户隐私黑盒列表
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let excludedSet = Set(settings.excludedBundleIDs.map { $0.lowercased() })
        let excludedApps = content.applications.filter { app in
            if app.processID == selfPID { return true }
            return excludedSet.contains(app.bundleIdentifier.lowercased())
        }

        let filter = SCContentFilter(
            display: targetDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        // 根据最大宽度按比例计算采集分辨率，兼顾清晰度与 GPU/带宽占用
        let nativePixelW = Int(Double(currentLogicalSize.width) * currentScaleFactor)
        let nativePixelH = Int(Double(currentLogicalSize.height) * currentScaleFactor)
        let targetMaxW = max(640, settings.captureMaxWidth)
        let ratio = nativePixelW > targetMaxW ? Double(targetMaxW) / Double(nativePixelW) : 1.0
        let outW = max(2, Int(Double(nativePixelW) * ratio) & ~1)
        let outH = max(2, Int(Double(nativePixelH) * ratio) & ~1)

        let config = SCStreamConfiguration()
        config.width = outW
        config.height = outH
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 3
        let clampedFPS = min(max(settings.captureFPS, 1), 15)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await newStream.startCapture()

        stateLock.withLock {
            self.stream = newStream
            self.previousLumaGrid = nil
        }

        await MainActor.run {
            self.isStreaming = true
            self.lastErrorMessage = nil
        }
    }

    /// 停止实时画面流
    func stopStreaming() async {
        let activeStream = stateLock.withLock { () -> SCStream? in
            let current = self.stream
            self.stream = nil
            return current
        }

        if let activeStream {
            try? await activeStream.stopCapture()
        }
        await MainActor.run {
            self.isStreaming = false
        }
    }

    /// FrameFence 帧对齐栅栏：等待产出比 afterFrameID 更新的一帧（防止动作执行后读到旧画面）
    func waitForFreshFrame(after afterFrameID: UInt64, timeoutMs: Int = 1200) async -> UInt64 {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            let currentID = stateLock.withLock { latestMeta?.frameID ?? 0 }
            if currentID > afterFrameID {
                return currentID
            }
            try? await Task.sleep(nanoseconds: 35_000_000)
        }
        return stateLock.withLock { latestMeta?.frameID ?? 0 }
    }

    /// 获取最新帧快照，按需编码为 JPEG Base64 或保存到磁盘供 MCP 工具验收
    func captureLatestSnapshot(
        includeBase64: Bool = true,
        saveToDisk: Bool = false,
        jpegQuality: Double = 0.72
    ) throws -> CapturedFrame {
        stateLock.lock()
        guard let cgImage = latestCGImage, var meta = latestMeta else {
            stateLock.unlock()
            throw ScreenCaptureEngineError.noFrameAvailable
        }
        stateLock.unlock()

        if includeBase64 || saveToDisk {
            guard let jpegData = encodeJPEG(image: cgImage, quality: jpegQuality) else {
                throw ScreenCaptureEngineError.encodingFailed
            }
            if includeBase64 {
                meta.jpegBase64 = jpegData.base64EncodedString()
            }
            if saveToDisk {
                let fileName = "frame_\(meta.frameID)_\(Int(meta.timestamp)).jpg"
                let url = AppSettings.shared.framesCacheDir.appendingPathComponent(fileName)
                try jpegData.write(to: url, options: .atomic)
                meta.savedPath = url.path
            }
        }
        return meta
    }

    /// 将 CGImage 编码为 JPEG Data
    private func encodeJPEG(image: CGImage, quality: Double) -> Data? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.2), 0.98)
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    /// 在 32x18 采样网格上极速计算帧间亮度变化分（耗时 < 0.05ms，几乎不占 CPU）
    private func computeFastChangeScore(pixelBuffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 1.0 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return 0.0 }

        let gridCols = 32
        let gridRows = 18
        var grid = [UInt8](repeating: 0, count: gridCols * gridRows)
        let ptr = baseAddr.assumingMemoryBound(to: UInt8.self)

        for r in 0..<gridRows {
            let y = (r * height) / gridRows
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            for c in 0..<gridCols {
                let x = (c * width) / gridCols
                let px = rowPtr.advanced(by: x * 4)
                // BGRA 亮度近似：(B + 2*G + R) >> 2
                let b = Int(px[0])
                let g = Int(px[1])
                let red = Int(px[2])
                grid[r * gridCols + c] = UInt8((b + g + g + red) >> 2)
            }
        }

        guard let prev = previousLumaGrid, prev.count == grid.count else {
            previousLumaGrid = grid
            return 1.0
        }

        var diffSum = 0
        for i in 0..<grid.count {
            diffSum += abs(Int(grid[i]) - Int(prev[i]))
        }
        previousLumaGrid = grid
        return min(Double(diffSum) / Double(grid.count * 255), 1.0)
    }
}

extension ScreenCaptureEngine: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let changeScore = computeFastChangeScore(pixelBuffer: pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // 仅在首帧或存在画面变化时刷新缓存 CGImage，静止桌面零额外开销
        stateLock.lock()
        let needRender = (latestCGImage == nil) || (changeScore >= 0.002)
        let nextID = (latestMeta?.frameID ?? 0) + 1
        stateLock.unlock()

        var renderedImage: CGImage?
        if needRender {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            renderedImage = ciContext.createCGImage(ciImage, from: ciImage.extent)
        }

        let meta = CapturedFrame(
            frameID: nextID,
            timestamp: Date().timeIntervalSince1970,
            displayIndex: currentDisplayIndex,
            pixelWidth: width,
            pixelHeight: height,
            logicalWidth: Double(currentLogicalSize.width),
            logicalHeight: Double(currentLogicalSize.height),
            scaleFactor: currentScaleFactor,
            changeScore: changeScore,
            jpegBase64: nil,
            savedPath: nil
        )

        stateLock.lock()
        if let renderedImage {
            self.latestCGImage = renderedImage
        }
        self.latestMeta = meta
        stateLock.unlock()

        DispatchQueue.main.async {
            self.latestFrameID = nextID
            self.latestChangeScore = changeScore
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            self.isStreaming = false
            self.lastErrorMessage = "实时流已停止：\(error.localizedDescription)"
        }
    }
}
