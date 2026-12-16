// App/main.swift
// OpenDive 单二进制双模式入口：
// 1. 传入 `--mcp`：无界面启动原生 MCP stdio 服务器，供 Claude Code / Codex 直接调用
// 2. 默认启动：运行完整的 macOS 原生菜单栏与悬浮窗桌面应用

import Foundation
import AppKit

if CommandLine.arguments.contains("--mcp") {
    let server = MCPStdioServer()
    server.run()
    exit(0)
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
