// IPC/LocalIPCServer.swift
// 内嵌在 OpenDive.app 主进程中的本机 Unix Domain Socket JSON-RPC 服务（~/.opendive/ipc.sock，权限 0600）：
// 让 `--mcp` 子进程低延迟复用主进程的 ScreenCaptureKit 实时流、Overlay 画布、TCC 权限与物理接管守卫

import Foundation
import Darwin

/// 内部 IPC 请求信封
struct IPCRequest: Codable {
    var method: String
    var params: [String: AnyCodable]?
}

/// 内部 IPC 响应信封
struct IPCResponse: Codable {
    var ok: Bool
    var result: AnyCodable?
    var error: String?
}

/// 轻量任意 JSON 值包装（用于 MCP / IPC 动态参数编解码）
struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = NSNull()
        } else if let b = try? container.decode(Bool.self) {
            self.value = b
        } else if let i = try? container.decode(Int.self) {
            self.value = i
        } else if let d = try? container.decode(Double.self) {
            self.value = d
        } else if let s = try? container.decode(String.self) {
            self.value = s
        } else if let arr = try? container.decode([AnyCodable].self) {
            self.value = arr.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            self.value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 类型")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let num as NSNumber:
            // 关键：必须用 CFBooleanGetTypeID 区分 NSNumber 中的 Bool 与数字 0/1，防止 0 被误编为 false
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                try container.encode(num.boolValue)
            } else {
                let objCType = String(cString: num.objCType)
                if objCType == "d" || objCType == "f" {
                    try container.encode(num.doubleValue)
                } else {
                    try container.encode(num.int64Value)
                }
            }
        case let b as Bool:
            try container.encode(b)
        case let i as Int:
            try container.encode(i)
        case let i64 as Int64:
            try container.encode(i64)
        case let u64 as UInt64:
            try container.encode(u64)
        case let d as Double:
            try container.encode(d)
        case let s as String:
            try container.encode(s)
        case let arr as [Any]:
            try container.encode(arr.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encode(String(describing: value))
        }
    }

    /// 便捷将任意 Encodable 转成 AnyCodable 字典/数组
    static func fromEncodable<T: Encodable>(_ obj: T) -> AnyCodable {
        guard let data = try? JSONEncoder().encode(obj),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return AnyCodable([String: Any]())
        }
        return AnyCodable(raw)
    }
}

/// 辅助构造 Unix Domain Socket 地址结构
func makeUnixSockAddr(path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(path.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard utf8.count < maxLen else { return nil }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
        memset(raw, 0, maxLen)
        memcpy(raw, utf8, utf8.count)
    }
    return addr
}

/// 主进程内运行的本地 IPC 服务端
final class LocalIPCServer {
    private let socketPath: String
    private weak var coordinator: OpenDiveCoordinator?
    private let acceptQueue = DispatchQueue(label: "com.opendive.ipc.accept", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var running: Bool = false

    init(socketPath: String, coordinator: OpenDiveCoordinator) {
        self.socketPath = socketPath
        self.coordinator = coordinator
    }

    func start() {
        guard !running else { return }
        signal(SIGPIPE, SIG_IGN)
        Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            fputs("[OpenDive] 创建 IPC socket 失败\n", stderr)
            return
        }

        guard var addr = makeUnixSockAddr(path: socketPath) else {
            Darwin.close(fd)
            fputs("[OpenDive] IPC socket 路径过长：\(socketPath)\n", stderr)
            return
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            fputs("[OpenDive] 绑定 IPC socket 失败：\(String(cString: strerror(errno)))\n", stderr)
            return
        }

        // 仅允许当前登录用户读写（0600）
        Darwin.chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }

        self.listenFD = fd
        self.running = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        Darwin.unlink(socketPath)
    }

    private func acceptLoop() {
        while running && listenFD >= 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if buffer.contains(0x0A) { // 读到换行符即处理一条请求
                break
            }
            if buffer.count > 4 * 1024 * 1024 { break }
        }

        guard let lineData = buffer.split(separator: 0x0A, maxSplits: 1).first,
              !lineData.isEmpty else {
            return
        }

        let sem = DispatchSemaphore(value: 0)
        var reply = IPCResponse(ok: false, result: nil, error: "内部服务不可用")

        Task {
            reply = await self.dispatchRequest(data: Data(lineData))
            sem.signal()
        }
        sem.wait()

        if var outData = try? JSONEncoder().encode(reply) {
            outData.append(0x0A)
            outData.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    var sent = 0
                    while sent < outData.count {
                        let w = Darwin.write(fd, base.advanced(by: sent), outData.count - sent)
                        if w <= 0 { break }
                        sent += w
                    }
                }
            }
        }
    }

    /// 路由来自 MCP 客户端的工具调用到主进程 Coordinator
    private func dispatchRequest(data: Data) async -> IPCResponse {
        guard let req = try? JSONDecoder().decode(IPCRequest.self, from: data) else {
            return IPCResponse(ok: false, result: nil, error: "IPC 请求 JSON 格式错误")
        }
        guard let coord = coordinator else {
            return IPCResponse(ok: false, result: nil, error: "OpenDive 主引擎尚未就绪")
        }

        let params = req.params ?? [:]

        do {
            switch req.method {
            case "status":
                let snap = await MainActor.run { coord.statusSnapshot() }
                return IPCResponse(ok: true, result: AnyCodable.fromEncodable(snap), error: nil)

            case "capture":
                let includeBase64 = (params["include_base64"]?.value as? Bool) ?? false
                let saveToDisk = (params["save_to_disk"]?.value as? Bool) ?? true
                try await coord.ensureStreamingStarted()
                let captureEng = await MainActor.run { coord.captureEngine }
                let prevID = await MainActor.run { captureEng.latestFrameID }
                _ = await captureEng.waitForFreshFrame(after: prevID, timeoutMs: 1200)
                let quality = await MainActor.run { coord.settings.config.jpegQuality }
                let frame = try captureEng.captureLatestSnapshot(
                    includeBase64: includeBase64,
                    saveToDisk: saveToDisk,
                    jpegQuality: quality
                )
                return IPCResponse(ok: true, result: AnyCodable.fromEncodable(frame), error: nil)

            case "ax_tree":
                let maxNodes = (params["max_nodes"]?.value as? Int) ?? 75
                let axEng = await MainActor.run { coord.axEngine }
                let snap = await axEng.captureSnapshot(maxNodes: maxNodes)
                await MainActor.run {
                    coord.updateFrontmostApp(snap.frontmostAppName)
                }
                return IPCResponse(ok: true, result: AnyCodable.fromEncodable(snap), error: nil)

            case "annotate":
                let shapeStr = (params["shape"]?.value as? String) ?? "box"
                let shape = OverlayShapeKind(rawValue: shapeStr) ?? .box
                let x = params["x"]?.value as? Double
                let y = params["y"]?.value as? Double
                let w = params["width"]?.value as? Double
                let h = params["height"]?.value as? Double
                let toX = params["to_x"]?.value as? Double
                let toY = params["to_y"]?.value as? Double
                let text = params["text"]?.value as? String
                let colorHex = (params["color"]?.value as? String) ?? "#22D3EE"
                let ttl = (params["ttl_seconds"]?.value as? Double) ?? 5.0
                let displayIdx = (params["display_index"]?.value as? Int) ?? 0
                let followWindow = (params["follow_window"]?.value as? Bool) ?? true

                let rect: NormalizedRect? = (x != nil && y != nil && w != nil && h != nil)
                    ? NormalizedRect(x: x!, y: y!, width: w!, height: h!)
                    : nil
                let pt = (x != nil && y != nil) ? NormalizedPoint(x: x!, y: y!).clamped() : nil
                let toPt = (toX != nil && toY != nil) ? NormalizedPoint(x: toX!, y: toY!).clamped() : nil

                let annotation = OverlayAnnotation(
                    kind: shape,
                    rect: rect,
                    point: pt,
                    fromPoint: shape == .arrow ? pt : nil,
                    toPoint: shape == .arrow ? toPt : nil,
                    text: text,
                    colorHex: colorHex,
                    ttlSeconds: ttl,
                    displayIndex: displayIdx
                )
                let stored = await MainActor.run { () -> OverlayAnnotation in
                    let finalAnn = coord.overlayManager.addAnnotation(annotation, attachToFrontmostWindow: followWindow)
                    coord.appendLog("action", "MCP 绘制标注：\(shape.rawValue) \(text ?? "")")
                    return finalAnn
                }
                return IPCResponse(ok: true, result: AnyCodable.fromEncodable(stored), error: nil)

            case "clear_overlay":
                await MainActor.run {
                    coord.overlayManager.clearAll()
                    coord.appendLog("info", "MCP 已清空屏幕标注")
                }
                return IPCResponse(ok: true, result: AnyCodable(["cleared": true]), error: nil)

            case "execute":
                guard let rawActions = params["actions"]?.value else {
                    return IPCResponse(ok: false, result: nil, error: "缺少 actions 数组参数")
                }
                let actionData = try JSONSerialization.data(withJSONObject: rawActions)
                let actions = try JSONDecoder().decode([DesktopAction].self, from: actionData)
                let logs = try await coord.executeDirectActions(actions)
                return IPCResponse(ok: true, result: AnyCodable(["executed": logs]), error: nil)

            case "run_task":
                guard let taskText = params["task"]?.value as? String, !taskText.isEmpty else {
                    return IPCResponse(ok: false, result: nil, error: "缺少 task 参数")
                }
                let hasKey = await MainActor.run { coord.settings.hasAPIKey }
                guard hasKey else {
                    return IPCResponse(ok: false, result: nil, error: "OpenDive 尚未配置 BYOK API Key；若需由外部 Agent 直接操控，请改用 opendive_capture + opendive_ax_tree + opendive_execute 工具组合。")
                }
                await MainActor.run {
                    coord.runNaturalLanguageTask(taskText)
                }
                return IPCResponse(ok: true, result: AnyCodable(["started": true, "task": taskText]), error: nil)

            case "stop":
                let reason = (params["reason"]?.value as? String) ?? "收到 MCP 急停指令"
                await MainActor.run {
                    coord.stopAndReset(reason: reason)
                }
                return IPCResponse(ok: true, result: AnyCodable(["stopped": true, "reason": reason]), error: nil)

            case "history":
                let store = await MainActor.run { coord.historyStore }
                if let sessionID = params["session_id"]?.value as? String, !sessionID.isEmpty {
                    let events = store.fetchEvents(sessionID: sessionID)
                    return IPCResponse(ok: true, result: AnyCodable.fromEncodable(events), error: nil)
                } else {
                    let limit = (params["limit"]?.value as? Int) ?? 20
                    let sessions = store.listRecentSessions(limit: limit)
                    return IPCResponse(ok: true, result: AnyCodable.fromEncodable(sessions), error: nil)
                }

            default:
                return IPCResponse(ok: false, result: nil, error: "未知 IPC 方法：\(req.method)")
            }
        } catch {
            return IPCResponse(ok: false, result: nil, error: error.localizedDescription)
        }
    }
}
