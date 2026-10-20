#!/bin/zsh
# 打包 Vela.app、用稳定身份签名(解决重编译丢 TCC 授权),装到 /Applications 并重启
# 用法: scripts/build-app.sh [配置]   配置=release(默认)|debug
# 签名身份:默认 VelaDev(登录钥匙串里的本机自签 codesigning 证书,非 Apple 签发);可用 VELA_IDENTITY 覆盖
set -euo pipefail

CONFIG="${1:-release}"
IDENTITY="${VELA_IDENTITY:-VelaDev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Vela.app"
INSTALL_PATH="/Applications/Vela.app"

cd "$ROOT"
echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/Vela"

echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleName</key><string>Vela</string>
    <key>CFBundleDisplayName</key><string>Vela</string>
    <key>CFBundleExecutable</key><string>Vela</string>
    <key>CFBundleIdentifier</key><string>com.gaozimeng.vela</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <!-- 纯菜单栏 app:无 Dock 图标、不抢焦点(与代码里的 accessory 策略双保险) -->
    <key>LSUIElement</key><true/>
    <!-- TCC 用法声明:缺任一项,首次启麦克风/语音识别直接崩溃 -->
    <key>NSMicrophoneUsageDescription</key>
    <string>Vela 需要使用麦克风来听写你的语音。</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Vela 使用系统语音识别把你说的话实时转成文字。</string>
</dict>
</plist>
EOF

cp "$BIN" "$APP/Contents/MacOS/Vela"
# SwiftPM 资源包(KeyboardShortcuts 的本地化等):Bundle.module 在 .app 里从 Contents/Resources 找
for bundle in "$BIN_DIR"/*.bundle(N); do
  cp -R "$bundle" "$APP/Contents/Resources/"
done

echo "==> codesign($IDENTITY;钥匙串可能要你输密码放行一次)"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"

echo "==> 验证"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|CDHash" || true
echo "==> 退出正在运行的 Vela"
osascript -e 'tell application id "com.gaozimeng.vela" to quit' 2>/dev/null || true
sleep 1
pkill -x Vela 2>/dev/null || true

echo "==> 安装到 $INSTALL_PATH"
rm -rf "$INSTALL_PATH"
cp -R "$APP" "$INSTALL_PATH"

echo "==> 启动"
open "$INSTALL_PATH"
echo "完成: $INSTALL_PATH(换签名身份后首次启动会重新走一遍 TCC 授权,此后重编译不再丢)"
