#!/bin/zsh
# 打包 Vela.app、用稳定身份签名(解决重编译丢 TCC 授权),装到 /Applications 并重启
# 用法: scripts/build-app.sh [配置]   配置=release(默认)|debug
# 签名身份:默认用登录钥匙串里有效的「Apple Development」证书(Xcode → Settings → Accounts → 点进 Team →
# Manage Certificates 里建,免费账号也行,约一年到期);可用 VELA_IDENTITY 覆盖。
# 不用自签证书:签名里没有开发者团队编号,钥匙串只认得某一次构建,每次重装后读密钥都要用户重新输密码(ADR-0013)
set -euo pipefail

CONFIG="${1:-release}"
IDENTITY="${VELA_IDENTITY:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Vela.app"
INSTALL_PATH="/Applications/Vela.app"

# 按指纹取,不按名字:过期的、被吊销的旧证书与新的同名,按名字签会报有歧义。
# 没有有效的就停,不悄悄换别的身份签:身份一变,辅助功能、录屏这些系统授权全部作废
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning | awk '/"Apple Development: / && !/CSSMERR_/ && !found { print $2; found = 1 }')"
  if [ -z "$IDENTITY" ]; then
    echo "✋ 登录钥匙串里没有有效的 Apple Development 证书(没建过,或已过期、被吊销)。" >&2
    echo "   在 Xcode → Settings → Accounts → 点进 Team → Manage Certificates 里新建一张,再重跑本脚本;" >&2
    echo "   要用别的身份签:VELA_IDENTITY=<证书名或指纹> scripts/build-app.sh" >&2
    exit 1
  fi
fi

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
    <!-- 界面只有中文:不写的话系统按英文算,自带的菜单项(编辑、窗口、退出…)都是英文 -->
    <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
    <key>CFBundleName</key><string>Vela</string>
    <key>CFBundleDisplayName</key><string>Vela</string>
    <key>CFBundleExecutable</key><string>Vela</string>
    <key>CFBundleIdentifier</key><string>com.gaozimeng.vela</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <!-- 应用图标:Assets.car 里的 AppIcon,由下面组装时的 actool 步骤编译进 Resources -->
    <key>CFBundleIconName</key><string>AppIcon</string>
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

# 应用图标:Icon Composer 包(Resources/AppIcon.icon)用 Xcode 的 actool 编译成 Assets.car。
# 不用老式 .icns:macOS 26 起,带图案的 .icns 会被系统缩小后放进一个灰白方块里。
# 包目录必须叫 AppIcon.icon(与 --app-icon AppIcon 对应),否则 actool 不报错也不产出。
if ! xcrun --find actool >/dev/null 2>&1; then
  echo "✋ 找不到 actool(需要完整 Xcode),应用图标编译不了" >&2
  exit 1
fi
echo "==> 编译应用图标"
# 中间的结果清单写进 .build(已忽略、随构建产物清理),不留临时目录
xcrun actool "$ROOT/Resources/AppIcon.icon" \
  --compile "$APP/Contents/Resources" \
  --notices --warnings --errors \
  --output-partial-info-plist "$BIN_DIR/icon-partial.plist" \
  --app-icon AppIcon \
  --enable-on-demand-resources NO \
  --development-region zh-Hans \
  --target-device mac \
  --minimum-deployment-target 27.0 \
  --platform macosx >/dev/null   # 标准输出是一大段结果清单,只有用 --errors 才看到的报错走标准错误
[ -f "$APP/Contents/Resources/Assets.car" ] || { echo "✋ actool 没产出 Assets.car" >&2; exit 1; }
# actool 会顺带给老系统生成一份 AppIcon.icns;应用最低就是 27.0、Info.plist 只认 CFBundleIconName,用不上,不留
rm -f "$APP/Contents/Resources/AppIcon.icns"

echo "==> codesign($IDENTITY;钥匙串可能要你输密码放行一次)"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"

echo "==> 验证"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|CDHash" || true
echo "==> 退出正在运行的 Vela"
osascript -e 'tell application id "com.gaozimeng.vela" to quit' 2>/dev/null || true
# 等它自己退完:退出时要先收掉还在跑的脚本命令(不理终止信号的满 1 秒才强杀)、写完记忆。
# 最多等 8 秒,到点还在就强行结束
waited=0
while pgrep -x Vela >/dev/null && [ "$waited" -lt 40 ]; do
  sleep 0.2
  waited=$((waited + 1))
done
if pgrep -x Vela >/dev/null; then
  echo "等了 8 秒 Vela 还没退完,强行结束"
  pkill -x Vela 2>/dev/null || true
fi

echo "==> 安装到 $INSTALL_PATH"
rm -rf "$INSTALL_PATH"
cp -R "$APP" "$INSTALL_PATH"

echo "==> 启动"
open "$INSTALL_PATH"
echo "完成: $INSTALL_PATH(换签名身份后首次启动要重新授权一遍,钥匙串也会再问一次;此后重新构建不再丢)"
