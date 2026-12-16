#!/usr/bin/env bash
# 编译并打包完整的 macOS 双进程应用包 dist/OpenDive.app：
# 1. 主程序 OpenDive.app（非沙盒，含麦克风与屏幕录制声明）
# 2. 内嵌沙盒热键守护进程 Contents/SharedSupport/OpenDiveHelper.app + LaunchAgents/OpenDiveHelper.plist
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "[1/4] 正在编译 OpenDive 与 OpenDiveHelper (release)..."
swift build -c release

MAIN_BIN="$ROOT_DIR/.build/release/OpenDive"
HELPER_BIN="$ROOT_DIR/.build/release/OpenDiveHelper"
APP_DIR="$ROOT_DIR/dist/OpenDive.app"
CONTENTS_DIR="$APP_DIR/Contents"
HELPER_APP_DIR="$CONTENTS_DIR/SharedSupport/OpenDiveHelper.app"
LAUNCH_AGENTS_DIR="$CONTENTS_DIR/Library/LaunchAgents"

echo "[2/4] 正在组装主程序与内嵌沙盒 Helper Bundle: $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources" "$HELPER_APP_DIR/Contents/MacOS" "$LAUNCH_AGENTS_DIR"

cp "$MAIN_BIN" "$CONTENTS_DIR/MacOS/OpenDive"
chmod +x "$CONTENTS_DIR/MacOS/OpenDive"

cp "$HELPER_BIN" "$HELPER_APP_DIR/Contents/MacOS/OpenDiveHelper"
chmod +x "$HELPER_APP_DIR/Contents/MacOS/OpenDiveHelper"

# 写入主程序 Info.plist
cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>OpenDive</string>
    <key>CFBundleExecutable</key>
    <string>OpenDive</string>
    <key>CFBundleIdentifier</key>
    <string>local.eileenes.opendive</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OpenDive</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>OpenDive 需要屏幕录制权限以通过 ScreenCaptureKit 实时感知桌面画面。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>OpenDive 需要麦克风权限以支持全双工实时语音交互与人声打断（Barge-in）。</string>
</dict>
</plist>
PLIST

# 写入沙盒热键 Helper Info.plist
cat > "$HELPER_APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>OpenDiveHelper</string>
    <key>CFBundleIdentifier</key>
    <string>local.eileenes.opendive.helper</string>
    <key>CFBundleName</key>
    <string>OpenDive Helper</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

# 写入 ServiceManagement LaunchAgent 描述文件
cat > "$LAUNCH_AGENTS_DIR/OpenDiveHelper.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>local.eileenes.opendive.helper</string>
    <key>BundleProgram</key>
    <string>Contents/SharedSupport/OpenDiveHelper.app/Contents/MacOS/OpenDiveHelper</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
</dict>
</plist>
PLIST

echo "[3/4] 正在生成临时 Entitlements 并分别执行本地 ad-hoc 签名..."
TMP_ENT_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_ENT_DIR"' EXIT

cat > "$TMP_ENT_DIR/helper.entitlements" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <true/>
</dict>
</plist>
ENT

cat > "$TMP_ENT_DIR/main.entitlements" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
    <key>com.apple.security.automation.apple-events</key>
    <true/>
</dict>
</plist>
ENT

codesign --force --sign - --entitlements "$TMP_ENT_DIR/helper.entitlements" "$HELPER_APP_DIR"
codesign --force --sign - --entitlements "$TMP_ENT_DIR/main.entitlements" "$APP_DIR"

echo "[4/4] ✅ 完整版打包完成：$APP_DIR"
echo "   主程序：$CONTENTS_DIR/MacOS/OpenDive"
echo "   沙盒守护：$HELPER_APP_DIR"
echo "   MCP 入口：\"$CONTENTS_DIR/MacOS/OpenDive\" --mcp"
