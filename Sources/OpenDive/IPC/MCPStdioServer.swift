// IPC/MCPStdioServer.swift
// 原生内置 MCP stdio 服务器（通过 `OpenDive --mcp` 启动）：
// 严格遵循 MCP JSON-RPC 2.0 协议，为 Claude Code / Codex 等 Agent 提供 8 个原生计算机操控与标注工具

import Foundation
import Darwin

/// 原生 MCP stdio 服务实现
final class MCPStdioServer {
    private let socketPath: String

    init(socketPath: String = AppSettings.shared.ipcSocketPath) {
        self.socketPath = socketPath
    }

    /// 阻塞式主循环：逐行读取 stdin JSON-RPC 请求并将结果刷新到 stdout
    func run() {
        signal(SIGPIPE, SIG_IGN)
        // 确保 stdout 无缓冲或每条响应后立即刷新
        setbuf(stdout, nil)

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            guard let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                writeError(id: NSNull(), code: -32700, message: "JSON 解析失败")
                continue
            }

            let method = json["method"] as? String ?? ""
            let idObj = json["id"]
            let params = json["params"] as? [String: Any] ?? [:]

            // Notification（无 id）按 MCP 规范无需回复
            if idObj == nil {
                continue
            }
            let reqID = idObj ?? NSNull()

            switch method {
            case "initialize":
                let clientVersion = (params["protocolVersion"] as? String) ?? "2025-06-18"
                writeResult(id: reqID, result: [
                    "protocolVersion": clientVersion,
                    "capabilities": [
                        "tools": ["listChanged": false]
                    ],
                    "serverInfo": [
                        "name": "opendive",
                        "version": "0.2.0"
                    ]
                ])

            case "ping":
                writeResult(id: reqID, result: [:])

            case "tools/list":
                writeResult(id: reqID, result: ["tools": toolDefinitions()])

            case "tools/call":
                let toolName = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                handleToolCall(id: reqID, name: toolName, arguments: arguments)

            default:
                writeError(id: reqID, code: -32601, message: "不支持的方法：\(method)")
            }
        }
    }

    /// 转发 MCP tools/call 到运行中的 OpenDive.app 本地 IPC Socket
    private func handleToolCall(id: Any, name: String, arguments: [String: Any]) {
        let methodMap: [String: String] = [
            "opendive_status": "status",
            "opendive_capture": "capture",
            "opendive_ax_tree": "ax_tree",
            "opendive_execute": "execute",
            "opendive_annotate": "annotate",
            "opendive_clear_overlay": "clear_overlay",
            "opendive_run_task": "run_task",
            "opendive_stop": "stop",
            "opendive_history": "history"
        ]

        guard let ipcMethod = methodMap[name] else {
            writeToolOutput(id: id, payload: ["ok": false, "error": "未知工具：\(name)"], isError: true)
            return
        }

        let response = sendIPCRequest(method: ipcMethod, params: arguments)
        if response.ok {
            let payload: [String: Any] = [
                "ok": true,
                "data": response.result?.value ?? [:]
            ]
            writeToolOutput(id: id, payload: payload, isError: false)
        } else {
            let payload: [String: Any] = [
                "ok": false,
                "error": response.error ?? "未知错误"
            ]
            writeToolOutput(id: id, payload: payload, isError: true)
        }
    }

    /// 通过 Unix Domain Socket 调用主进程 OpenDive.app
    private func sendIPCRequest(method: String, params: [String: Any]) -> IPCResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return IPCResponse(ok: false, result: nil, error: "创建本地 IPC Socket 失败")
        }
        defer { Darwin.close(fd) }

        guard var addr = makeUnixSockAddr(path: socketPath) else {
            return IPCResponse(ok: false, result: nil, error: "无效的 IPC 路径")
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            return IPCResponse(
                ok: false,
                result: nil,
                error: "无法连接到运行中的 OpenDive.app（socket: \(socketPath)）。请先启动 OpenDive.app 并在系统设置中授予屏幕录制与辅助功能权限。"
            )
        }

        let req = IPCRequest(method: method, params: params.mapValues { AnyCodable($0) })
        guard var reqData = try? JSONEncoder().encode(req) else {
            return IPCResponse(ok: false, result: nil, error: "序列化 IPC 请求失败")
        }
        reqData.append(0x0A)

        reqData.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                var sent = 0
                while sent < reqData.count {
                    let w = Darwin.write(fd, base.advanced(by: sent), reqData.count - sent)
                    if w <= 0 { break }
                    sent += w
                }
            }
        }

        var respData = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            respData.append(chunk, count: n)
            if respData.contains(0x0A) { break }
        }

        guard let line = respData.split(separator: 0x0A, maxSplits: 1).first,
              let decoded = try? JSONDecoder().decode(IPCResponse.self, from: Data(line)) else {
            return IPCResponse(ok: false, result: nil, error: "OpenDive.app 未返回有效响应")
        }
        return decoded
    }

    private func writeToolOutput(id: Any, payload: [String: Any], isError: Bool) {
        let jsonText: String
        if let d = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let s = String(data: d, encoding: .utf8) {
            jsonText = s
        } else {
            jsonText = "{}"
        }
        writeResult(id: id, result: [
            "content": [
                ["type": "text", "text": jsonText]
            ],
            "structuredContent": payload,
            "isError": isError
        ])
    }

    private func writeResult(id: Any, result: [String: Any]) {
        writeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ])
    }

    private func writeError(id: Any, code: Int, message: String) {
        writeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }

    private func writeJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let line = String(data: data, encoding: .utf8) else { return }
        print(line)
        fflush(stdout)
    }

    /// 导出给外部 Agent（Claude Code / Codex 等）的 8 个原生 MCP 工具 Schema
    private func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "opendive_status",
                "description": "查询 OpenDive 当前状态机（idle/capturing/executing/interrupted）、实时流帧号、屏幕录制/辅助功能权限、前台应用及模型配置状态。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:]
                ]
            ],
            [
                "name": "opendive_capture",
                "description": "从运行中的 ScreenCaptureKit 实时画面流提取最新一帧（已自动排除 OpenDive 自身浮窗与隐私列表应用），默认保存到本地 JPG 并返回路径与分辨率。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "save_to_disk": ["type": "boolean", "description": "是否落盘为 JPG 文件并返回路径（默认 true）"],
                        "include_base64": ["type": "boolean", "description": "是否在响应中附带 JPEG Base64（默认 false）"]
                    ]
                ]
            ],
            [
                "name": "opendive_ax_tree",
                "description": "获取前台应用的紧凑 macOS 无障碍（Accessibility）控件树、与上一帧的增量 Diff 以及当前是否聚焦安全密码框。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "max_nodes": ["type": "integer", "description": "最多扫描控件节点数（默认 75）"]
                    ]
                ]
            ],
            [
                "name": "opendive_execute",
                "description": "在物理鼠标/双 Esc 毫秒级接管守卫保护下，批量执行 1 条或多条桌面动作（支持 move/click/double_click/right_click/drag/scroll/type_text/key_combo/wait/annotate/clear_overlay），所有坐标均使用归一化 [0.0, 1.0]。",
                "inputSchema": [
                    "type": "object",
                    "required": ["actions"],
                    "properties": [
                        "actions": [
                            "type": "array",
                            "description": "动作列表，每项包含 type 及对应的 x/y/toX/toY/text/keys/durationMs/label 等字段",
                            "items": ["type": "object"]
                        ]
                    ]
                ]
            ],
            [
                "name": "opendive_annotate",
                "description": "在全屏透明点击穿透 Overlay 上绘制图形引导标注（box/circle/arrow/label/ripple），不遮挡也不劫持鼠标操作，到期自动淡出。",
                "inputSchema": [
                    "type": "object",
                    "required": ["shape"],
                    "properties": [
                        "shape": ["type": "string", "enum": ["box", "circle", "arrow", "label", "ripple"]],
                        "x": ["type": "number", "description": "归一化 X 坐标（0.0~1.0）"],
                        "y": ["type": "number", "description": "归一化 Y 坐标（0.0~1.0）"],
                        "width": ["type": "number", "description": "box 归一化宽度"],
                        "height": ["type": "number", "description": "box 归一化高度"],
                        "to_x": ["type": "number", "description": "arrow 终点 X"],
                        "to_y": ["type": "number", "description": "arrow 终点 Y"],
                        "text": ["type": "string", "description": "标注文字说明"],
                        "color": ["type": "string", "description": "十六进制颜色，如 #22D3EE"],
                        "ttl_seconds": ["type": "number", "description": "自动消失秒数，默认 5.0"],
                        "follow_window": ["type": "boolean", "description": "是否随当前目标窗口拖动实时跟随（默认 true）"]
                    ]
                ]
            ],
            [
                "name": "opendive_clear_overlay",
                "description": "立即清除所有显示器上的 Overlay 屏幕标注与虚拟光标。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:]
                ]
            ],
            [
                "name": "opendive_run_task",
                "description": "下发一条自然语言桌面任务，交由 OpenDive 内置 BYOK 模型闭环自主执行（需先在设置中填写 API Key）。",
                "inputSchema": [
                    "type": "object",
                    "required": ["task"],
                    "properties": [
                        "task": ["type": "string", "description": "自然语言任务描述"]
                    ]
                ]
            ],
            [
                "name": "opendive_stop",
                "description": "紧急停止当前所有动作执行，释放按住的键鼠并恢复空闲状态。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string", "description": "停止原因说明"]
                    ]
                ]
            ],
            [
                "name": "opendive_history",
                "description": "查询 SQLite 本地任务检查点与历史记录：不传 session_id 时返回最近会话列表，传入 session_id 时返回该会话的完整时间线事件。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": ["type": "string", "description": "可选，指定会话 ID 查看详细时间线"],
                        "limit": ["type": "integer", "description": "可选，返回最近多少条会话（默认 20）"]
                    ]
                ]
            ]
        ]
    }
}
