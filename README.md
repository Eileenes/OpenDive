# OpenDive

**开源、纯原生 Swift 打造的 macOS 实时 Computer-Use 桌面协作引擎。**

零第三方依赖、BYOK 模型自由切换、端侧隐私窗口遮罩、全双工实时语音（Realtime / Live）、全屏透明点击穿透 Overlay 标注、物理鼠标/双 Esc 毫秒级接管、高危操作审批弹窗、SQLite 历史回放，以及 **原生内置 9 工具 MCP stdio Server**。

[快速开始](#快速开始) · [核心能力](#核心能力) · [系统架构](#系统架构) · [BYOK 模型与语音](#byok-模型与全双工语音接入) · [原生 MCP 接入](#原生-mcp-server-接入) · [安全与隐私](#安全与隐私设计) · [English Summary](#english-summary)

---

## 为什么做 OpenDive？

传统的桌面 Computer-Use 工具往往依赖“反复截屏落盘 → 串行请求 → 单步点击”的慢闭环，体验割裂且缺乏屏幕反馈与安全接管；而闭源的桌面实时 Agent 通常绑定特定订阅、无法在推流前屏蔽隐私窗口，也难以直接开放给本地编码 Agent 调度。

**OpenDive** 完全基于 macOS 原生系统框架（Swift + AppKit + SwiftUI + ScreenCaptureKit + AVAudioEngine + CGEvent + libsqlite3）从零构建，目标是在开源、可控、隐私优先的前提下提供丝滑的实时人机桌面协作体验：

- **端侧原生低延迟**：`ScreenCaptureKit`（`SCStream`）GPU 零拷贝实时流 + 32×18 轻量帧差去重 + `FrameFence` 帧同步栅栏，静止桌面几乎零额外编码开销。
- **双轨混合感知**：实时画面流 + 后台独立线程增量无障碍树（AX Tree Diff），兼顾视觉泛化与精准控件语义。
- **零 API Key 即可体验**：内置交互式「闭环演示」、高危审批门自检、本地麦克风 VAD 监听与历史轨迹回放，拿到代码即可完整验证全部原生能力。
- **BYOK 模型无关**：随时填入 OpenAI / OpenAI 兼容接口（OpenRouter、DeepSeek、Qwen、本地 Ollama 等）/ Google Gemini / Anthropic Claude 的 API Key 即可跑通真实跨 App 视觉或全双工语音闭环。
- **原生内置 MCP Server**：单二进制双模式（`OpenDive --mcp`），通过本地 `0600` Unix Domain Socket 复用主进程的实时流、Overlay 画布与系统权限，直接赋能 Claude Code / Codex / Cursor 等 Agent。

---

## 核心能力

| 模块 | 能力说明 |
| :--- | :--- |
| **实时画面流与隐私排除** | `ScreenCaptureKit` 持续捕获（1–15 FPS 可调），自动剔除 OpenDive 自身浮窗/Overlay 以及用户自定义的隐私 App（默认已排除 1Password 与钥匙串访问），敏感画面不离开本机。 |
| **后台增量 AX 感知** | 独立后台串行队列扫描前台应用紧凑控件树并计算前后版本增量 Diff，受行数预算控制，同时实时检测 `AXSecureTextField` 安全密码框。 |
| **全屏透明点击穿透 Overlay** | 多显示器透明 `NSPanel`（`ignoresMouseEvents = true`，`.screenSaver` 层级），支持框选、圆形圈注、贝塞尔手绘指引箭头、悬浮步骤标签、点击波纹光环、独立 Agent 虚拟光标，并支持 **随目标窗口拖动 30Hz 实时跟随**。 |
| **毫秒级物理接管守卫** | 全局只读 `CGEventTap` 守卫，程序合成事件自带 `MAGIC_TAG` 标识；执行期间一旦检测到物理鼠标位移超阈值、物理点击或 **双击 `Esc`**，毫秒级中止任务并自动释放所有长按键/鼠标防卡死。 |
| **安全输入与高危审批门** | 采用剪贴板备份→粘贴→还原方案彻底规避中文 IME 输入法乱码；安全密码框硬拒自动输入；命中删除文件、危险终端命令（`rm -rf` / `sudo` / `DROP TABLE` / `git push -f` 等）、发送消息/支付语义时自动挂起并弹出作用域绑定审批卡（批准仅本次 / 跳过此步 / 中止任务）。 |
| **全双工实时语音** | 基于 `AVAudioEngine` + 端侧 VAD 与人声插话打断（Barge-in）：填 OpenAI Key 直连 Realtime API，填 Gemini Key 直连 Gemini Live（音频 + 1 FPS 实时画面流），无 Key 自动切换本地麦克风 VAD 监测模式。 |
| **SQLite 检查点与视觉回放** | 基于系统 `libsqlite3`（WAL 模式，`~/.opendive/history.sqlite`）自动留存每次会话的思考、动作、审批、中断与关键帧，支持在透明 Overlay 上一键视觉重放历史轨迹（不产生真实点击）。 |
| **独立沙盒常驻热键 Helper** | 内嵌开启 `App Sandbox` 的 `OpenDiveHelper.app` 与 `LaunchAgent` 描述文件，通过 `ServiceManagement` 一键启用后台常驻热键监听（主程序关闭时按 `Option + Space` 也可秒拉起）。 |
| **原生 9 工具 MCP Server** | `OpenDive --mcp` 标准 JSON-RPC 2.0 stdio 服务，一键接入 Claude Code、Codex、Cursor、Antigravity 等支持 MCP 的客户端。 |

---

## 系统架构

```text
┌────────────────────────────────────────────────────────────────────┐
│  OpenDiveHelper.app（App Sandbox · LaunchAgent）                   │
│  └─ CarbonHotKey 全局热键 (⌥Space) ──▶ 秒拉起或通知主程序切换显隐   │
└────────────────────────────────────────────────────────────────────┘
                                │
┌───────────────────────────────▼────────────────────────────────────┐
│  OpenDive.app（纯原生 Swift · AppKit + SwiftUI + AVAudioEngine）    │
│                                                                    │
│  1. ScreenCaptureEngine   SCStream 实时流 · 帧差去重 · 隐私 App 排除│
│  2. AXPerceptionEngine    后台增量 AX Tree Diff · 密码框安全检测    │
│  3. VoiceSessionEngine    AVAudioEngine · VAD/Barge-in · Live WS   │
│  4. OpenDiveCoordinator   状态机 · Action Chunking · BYOK 路由器    │
│  5. ActionApprovalGate    确定性风险规则 · 悬浮作用域绑定审批卡     │
│  6. InputExecutor & Guard CGEvent/AX 混合执行 · MAGIC_TAG 物理接管  │
│  7. OverlayManager        多屏透明穿透画布 · 手绘动效 · 窗口跟随    │
│  8. HistoryStore (SQLite) 任务检查点持久化 · Overlay 轨迹视觉回放   │
│  9. LocalIPCServer        ~/.opendive/ipc.sock (0600 仅当前用户)    │
└───────────────────────────────▲────────────────────────────────────┘
                                │ Unix Domain Socket (JSON-RPC)
┌───────────────────────────────┴────────────────────────────────────┐
│  OpenDive --mcp（原生 MCP stdio Server · 9 Tools）                  │
│  └─ Claude Code / Codex CLI / Cursor / 任意 MCP Agent 宿主         │
└────────────────────────────────────────────────────────────────────┘
```

---

## 快速开始

### 1. 环境要求

- **macOS 14.0+**（推荐 Apple Silicon，已在 macOS 26 / Swift 6.2 验证通过）
- **Xcode Command Line Tools**（或完整 Xcode，`swift build` 可用即可）
- 零外部 Swift Package 依赖，无需 CocoaPods / Homebrew 额外装库

### 2. 编译并打包 `.app`

```bash
git clone https://github.com/Eileenes/OpenDive.git
cd OpenDive
chmod +x scripts/bundle_app.sh
./scripts/bundle_app.sh
```

脚本会以 Release 模式编译主程序 `OpenDive` 和沙盒守护进程 `OpenDiveHelper`，自动组装 `dist/OpenDive.app`（内嵌 `OpenDiveHelper.app` 与 `LaunchAgents/OpenDiveHelper.plist`）并执行本地 ad-hoc 签名。

### 3. 启动与授予权限

```bash
open dist/OpenDive.app
```

首次启动会在屏幕下方弹出悬浮毛玻璃指令条（后续可随时按 **`Option + Space`** 呼出/隐藏，或在顶部菜单栏点击图标操作）：

1. 点击悬浮条右上角齿轮 → **「权限与隐私」**；
2. 按需授予以下标准 macOS 权限（**无需 Full Disk Access**）：
   - **辅助功能（Accessibility）**：用于键鼠执行、AX 增量树感知与物理鼠标接管守卫；
   - **屏幕录制（Screen Recording）**：用于 `ScreenCaptureKit` 实时画面流；
   - **麦克风（Microphone，可选）**：仅在使用实时语音交互时申请。
3. 可选开启 **「独立沙盒常驻热键守护进程」**，并在「隐私排除应用」中增减需要屏蔽出画面流的敏感 App Bundle ID。

### 4. 零 API Key 立即验收

无需配置任何 API Key，即可在悬浮条直接验收全部核心机制：

- **闭环演示**：点击「闭环演示」，屏幕会实时画出渐进式框选、贝塞尔手绘箭头、圆形焦点圈注并展示青色 Agent 虚拟光标巡航；**中途随手晃动物理鼠标或双击 `Esc`**，即可验证毫秒级停机接管。
- **高危审批弹窗**：点击黄色盾牌图标，触发一次安全模拟的高危命令审批弹窗（不会执行任何真实命令）。
- **语音 VAD 监测**：点击「语音」按钮，实时查看麦克风动态音量柱并测试人声打断反馈。
- **历史轨迹回放**：打开「设置 → 历史与回放」，选择刚跑完的记录并点击「屏幕轨迹回放」，即可在透明 Overlay 上重播操作路径。

---

## BYOK 模型与全双工语音接入

打开「设置 → 模型与参数」即可随时填入 API Key：

| 协议预设 | 默认 Base URL | 视觉闭环 | 全双工实时语音 |
| :--- | :--- | :--- | :--- |
| **OpenAI / 兼容协议** | `https://api.openai.com/v1`（可改任意兼容网关 / Ollama） | 支持（`/chat/completions` + Vision JSON） | 支持 OpenAI Realtime API WebSocket |
| **Google Gemini** | `https://generativelanguage.googleapis.com/v1beta` | 支持（`generateContent` + JSON 模式） | 支持 Gemini Live（音频 + 1 FPS 画面流） |
| **Anthropic Claude** | `https://api.anthropic.com/v1` | 支持（`/messages` + Vision） | 本地麦克风 VAD 模式 |

- API Key 默认保存在仅当前用户可读写的 `~/.opendive/secrets.json`（POSIX 权限 `0600`），也可以通过环境变量 `OPENDIVE_API_KEY` 注入。

---

## 原生 MCP Server 接入

只要 `OpenDive.app` 处于运行状态，外部 Coding Agent 即可直接通过 `OpenDive --mcp` 调用其全部视觉感知、动作执行、透明标注与历史查询能力，**外部 Agent 宿主本身无需额外申请系统录屏/辅助功能权限**。

### Claude Code

```bash
claude mcp add --scope user opendive -- "/绝对路径/OpenDive/dist/OpenDive.app/Contents/MacOS/OpenDive" --mcp
```

### Codex CLI

```bash
codex mcp add opendive -- "/绝对路径/OpenDive/dist/OpenDive.app/Contents/MacOS/OpenDive" --mcp
```

### 通用 MCP JSON（Cursor / Antigravity / Claude Desktop）

> 在「设置 → 原生 MCP」页面中可直接一键复制已填好当前实际路径的配置。

```json
{
  "mcpServers": {
    "opendive": {
      "command": "/绝对路径/OpenDive/dist/OpenDive.app/Contents/MacOS/OpenDive",
      "args": ["--mcp"]
    }
  }
}
```

### 内置 9 个 MCP 工具

| 工具名 | 作用 |
| :--- | :--- |
| `opendive_status` | 查询实时状态机、画面流帧号、系统权限状态、语音/审批状态与当前模型配置 |
| `opendive_capture` | 从运行中的 `ScreenCaptureKit` 流提取最新帧（已自动排除自身与隐私列表），支持落盘 JPG 或返回 Base64 |
| `opendive_ax_tree` | 获取前台应用的紧凑 macOS 无障碍控件树、与上一帧的增量 Diff 及安全密码框焦点状态 |
| `opendive_execute` | 在物理接管守卫与高危审批门保护下批量执行动作（`move` / `click` / `double_click` / `right_click` / `drag` / `scroll` / `type_text` / `key_combo` / `wait` / `annotate` / `clear_overlay`），统一采用归一化坐标 `[0.0, 1.0]` |
| `opendive_annotate` | 在透明穿透 Overlay 上绘制图形引导（`box` / `circle` / `arrow` / `label` / `ripple`），支持 `follow_window` 随目标窗口拖动实时跟随 |
| `opendive_clear_overlay` | 清空所有显示器上的 Overlay 标注与虚拟光标 |
| `opendive_run_task` | 下发自然语言桌面任务交由内置 BYOK 闭环自主执行 |
| `opendive_stop` | 急停当前执行，立即释放所有按住的键鼠并恢复空闲 |
| `opendive_history` | 查询 SQLite 本地历史任务列表，或按 `session_id` 读取完整检查点时间线 |

---

## 快捷键速查

| 快捷键 | 功能 |
| :--- | :--- |
| `Option + Space` | 全局呼出 / 隐藏悬浮指令条（开启沙盒 Helper 后，主程序关闭时也可拉起） |
| **物理晃动鼠标** 或 **双击 `Esc`** | 执行期间毫秒级中止 AI 操作并立即交还控制权 |
| `Control + Option + Esc` | 全局强制急停 |

---

## 安全与隐私设计

- **端侧隐私遮罩**：通过 `SCContentFilter` 的 `excludingApplications` 在 GPU 采集阶段即剔除 OpenDive 自身与用户设定的敏感应用窗口，绝不发往模型接口。
- **密码框硬保护**：`AXPerceptionEngine` 跳过密码框明文读取（统一脱敏为 `[密码框-已脱敏]`），`InputExecutor` 检测到当前焦点为 `AXSecureTextField` 时直接拒绝自动输入。
- **防卡键与防失控**：任何物理接管或急停都会触发 `cancelAndReleaseHeldInputs()`，强制释放已按下的修饰键与鼠标键。
- **本机最小权限落盘**：配置目录 `~/.opendive` 权限 `0700`，密钥文件 `secrets.json`、本地 IPC Socket `ipc.sock` 及历史库 `history.sqlite` 均为 `0600`（仅当前登录用户可访问）。
- **合规说明**：本项目为完全独立编写的开源 Clean-room 实现，与 OpenAI 及任何商业闭源产品无隶属关系。

---

## 项目目录结构

```text
OpenDive/
├── Package.swift                             # SwiftPM 双目标定义（OpenDive + OpenDiveHelper）
├── LICENSE                                   # MIT 开源许可
├── scripts/
│   └── bundle_app.sh                         # Release 编译、双进程 App Bundle 组装与本地签名
└── Sources/
    ├── OpenDiveHelper/
    │   └── main.swift                        # 沙盒常驻热键守护进程（CarbonHotKey + NSWorkspace）
    └── OpenDive/
        ├── App/
        │   ├── main.swift                    # 单二进制双入口（GUI 应用 / `--mcp` stdio Server）
        │   ├── AppDelegate.swift             # 菜单栏、悬浮窗、全局热键与本地 IPC 生命周期
        │   └── AppSettings.swift             # BYOK 模型配置、隐私排除列表与 0600 密钥存储
        ├── Core/
        │   ├── Models.swift                  # 状态机、动作原语、标注原语、审批与历史模型
        │   ├── Coordinator.swift             # 中枢编排器（感知→决策→审批→执行→留痕→回放）
        │   └── ModelProvider.swift           # OpenAI 兼容 / Gemini / Anthropic BYOK 适配器
        ├── Capture/
        │   ├── ScreenCaptureEngine.swift     # ScreenCaptureKit 实时流、帧差去重与 FrameFence
        │   └── AXPerceptionEngine.swift      # 后台增量无障碍控件树 Diff 与密码框检测
        ├── Control/
        │   ├── InputExecutor.swift           # 多屏归一化坐标、缓动移动、中文安全输入与防卡键
        │   ├── PhysicalInputGuard.swift      # CGEventTap 物理鼠标/双 Esc 毫秒级接管守卫
        │   ├── ActionApprovalGate.swift      # 确定性高危操作评估与作用域绑定审批门
        │   ├── GlobalHotKey.swift            # Carbon 全局热键管理
        │   └── HelperAgentManager.swift      # SMAppService LaunchAgent 守护进程管理
        ├── Overlay/
        │   ├── OverlayManager.swift          # 多屏透明穿透画布、手绘动效与 Agent 虚拟光标
        │   └── WindowTracker.swift           # 目标窗口 30Hz 位置追踪（标注跟随窗口移动）
        ├── Voice/
        │   └── VoiceSessionEngine.swift      # AVAudioEngine + VAD/Barge-in + Realtime/Live WS
        ├── Storage/
        │   └── HistoryStore.swift            # 系统 libsqlite3 WAL 会话检查点与历史存储
        ├── IPC/
        │   ├── LocalIPCServer.swift          # 主进程内嵌 Unix Domain Socket JSON-RPC 服务
        │   └── MCPStdioServer.swift          # 原生 9 工具 MCP stdio Server
        └── UI/
            ├── FloatingComposerView.swift    # 液态毛玻璃悬浮指令条、实时语音波形与日志抽屉
            ├── ApprovalPanelView.swift       # 高危动作范围绑定悬浮审批卡
            ├── SettingsView.swift            # BYOK、权限与隐私、原生 MCP 配置页
            └── HistoryView.swift             # SQLite 任务历史时间线与屏幕轨迹视觉回放页
```

---

## English Summary

**OpenDive** is an open-source, zero-dependency, native Swift real-time computer-use engine for macOS (14.0+, Apple Silicon). It pairs a `ScreenCaptureKit` live video stream (with self-window and privacy-app exclusion) and a background incremental Accessibility-tree diff engine with a multi-display click-through transparent **Overlay** (window-following annotations, animated strokes, and an independent Agent virtual cursor), millisecond human-in-the-loop takeover via `CGEventTap` (move the physical mouse or double-press `Esc`), a deterministic high-risk **Approval Gate**, full-duplex voice (`AVAudioEngine` + VAD/barge-in + OpenAI Realtime / Gemini Live WebSockets + local VAD monitor), `libsqlite3` session checkpoints with visual replay, a sandboxed `OpenDiveHelper` LaunchAgent, and a **native 9-tool MCP stdio server** (`OpenDive --mcp`) for Claude Code, Codex, and other MCP hosts.

Build & launch:

```bash
./scripts/bundle_app.sh
open dist/OpenDive.app
```

Licensed under the [MIT License](LICENSE) © 2026 Eileenes.
