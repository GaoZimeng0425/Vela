#!/bin/zsh
# 打包 VoiceOS.app 并用稳定身份签名(解决重编译丢 TCC 授权)
# 用法: scripts/build-app.sh [配置]   配置=release(默认)|debug
# 签名身份:默认 octok-dev(钥匙串里的自签 codesigning 证书);可用 VOICEOS_IDENTITY 覆盖
set -euo pipefail

CONFIG="${1:-release}"
IDENTITY="${VOICEOS_IDENTITY:-octok-dev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/VoiceOS.app"

cd "$ROOT"
echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/VoiceOS"

echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleName</key><string>VoiceOS</string>
    <key>CFBundleDisplayName</key><string>VoiceOS</string>
    <key>CFBundleExecutable</key><string>VoiceOS</string>
    <key>CFBundleIdentifier</key><string>com.gaozimeng.voiceos</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <!-- 纯菜单栏 app:无 Dock 图标、不抢焦点(与代码里的 accessory 策略双保险) -->
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

cp "$BIN" "$APP/Contents/MacOS/VoiceOS"

echo "==> codesign($IDENTITY;钥匙串可能要你输密码放行一次)"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"

echo "==> 验证"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|CDHash" || true
echo "完成: $APP(首次 open 会重新走一遍 TCC 授权,此后重编译不再丢)"
