#!/bin/bash
# 构建 Debrief.app（不需要 Xcode，只要命令行工具）。用法：./build.sh [--install]
set -euo pipefail
cd "$(dirname "$0")"

LOG="$(mktemp)"
if ! swift build -c release >"$LOG" 2>&1; then
  # 编译失败就停下，不要把上一次留下的旧程序装上去
  grep -E "error:" "$LOG" | head -20
  echo "构建失败，没有安装。完整日志：$LOG"
  exit 1
fi
grep -E "warning:" "$LOG" | grep -v "ld: warning" | head -5 || true
rm -f "$LOG"
BIN=".build/release/Debrief"
[ -x "$BIN" ] || { echo "构建失败"; exit 1; }

APP="build/Debrief.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/core"
cp "$BIN" "$APP/Contents/MacOS/Debrief"
cp core/debrief.py "$APP/Contents/Resources/core/"
cp -R core/templates "$APP/Contents/Resources/core/"
# App 图标：改了 tools/make_icon.swift 后删掉 Resources/AppIcon.icns 即可重新生成
if [ ! -f Resources/AppIcon.icns ]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  swift tools/make_icon.swift iconset "$ICONSET" barslines graphite
  mkdir -p Resources && iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Debrief</string>
  <key>CFBundleDisplayName</key><string>Debrief</string>
  <key>CFBundleIdentifier</key><string>local.debrief.menubar</string>
  <key>CFBundleExecutable</key><string>Debrief</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.6.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>读取录音设备上的录音文件并导入到本机。</string>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "已生成 $PWD/$APP"

if [ "${1:-}" = "--install" ]; then
  # 正在处理录音时重装会把处理打断（下次能接着做，但这次白等了）。除非明确要求，先停下
  if pgrep -f "core/debrief.py run" >/dev/null 2>&1 && [ "${2:-}" != "--force" ]; then
    echo "Debrief 正在处理录音，现在安装会打断它。等处理完再装，或者用 ./build.sh --install --force 强制安装。"
    exit 2
  fi
  pkill -x Debrief 2>/dev/null || true
  rm -rf "$HOME/Applications/Debrief.app"
  # 旧名字 Mini2S 的版本：先退出并删掉，数据和设置会在新版首次启动时自动迁移
  pkill -x Mini2S 2>/dev/null || true
  rm -rf "$HOME/Applications/Mini2S.app"
  mkdir -p "$HOME/Applications"
  cp -R "$APP" "$HOME/Applications/"
  # 删掉构建目录里的这份，免得系统把它也当成一个 App（聚焦搜索、打开方式里出现两个）
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$APP" 2>/dev/null || true
  rm -rf "$APP"
  open "$HOME/Applications/Debrief.app"
  echo "已安装并启动：~/Applications/Debrief.app"
fi
