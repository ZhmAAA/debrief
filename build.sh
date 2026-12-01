#!/bin/bash
# 构建 Mini2S.app（不需要 Xcode，只要命令行工具）。用法：./build.sh [--install]
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release 2>&1 | grep -vE "^\[|Compiling|Build complete|Building for" || true
BIN=".build/release/Mini2SBar"
[ -x "$BIN" ] || { echo "构建失败"; exit 1; }

APP="build/Mini2S.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/core"
cp "$BIN" "$APP/Contents/MacOS/Mini2S"
cp core/mini2s.py "$APP/Contents/Resources/core/"
cp -R core/templates "$APP/Contents/Resources/core/"
# App 图标：改了 tools/make_icon.swift 后删掉 Resources/AppIcon.icns 即可重新生成
if [ ! -f Resources/AppIcon.icns ]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  swift tools/make_icon.swift iconset "$ICONSET" barslines indigo
  mkdir -p Resources && iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Mini2S</string>
  <key>CFBundleDisplayName</key><string>Mini 2S 录音</string>
  <key>CFBundleIdentifier</key><string>local.mini2s.menubar</string>
  <key>CFBundleExecutable</key><string>Mini2S</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>读取 Mini 2S 上的录音文件并导入到本机。</string>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "已生成 $PWD/$APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x Mini2S 2>/dev/null || true
  rm -rf "$HOME/Applications/Mini2S.app"
  mkdir -p "$HOME/Applications"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/Mini2S.app"
  echo "已安装并启动：~/Applications/Mini2S.app"
fi
