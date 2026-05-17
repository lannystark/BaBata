#!/bin/bash
# BaBaTa 一键部署脚本
# 用法: bash install.sh
set -e

BABATA_DIR="$HOME/Projects/BaBaTa"
CLIENT_DIR="$HOME/Projects/BaBaTaClient"
LAUNCHER_DIR="$HOME/Projects/BaBaTaLauncher"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DESKTOP_APP="$HOME/Desktop/BaBaTa.app"

echo ""
echo "🌟 BaBaTa 一键部署"
echo "==================="
echo ""

# ── 0. 检查前置条件 ──
echo "🔍 检查环境..."

if ! command -v swiftc &>/dev/null; then
    echo "❌ 未找到 swiftc，请先安装 Xcode Command Line Tools:"
    echo "   xcode-select --install"
    exit 1
fi
echo "   ✅ swiftc"

if ! command -v python3 &>/dev/null; then
    echo "❌ 未找到 python3"
    exit 1
fi
echo "   ✅ python3"

# 检查 Hermes Gateway
if curl -s -o /dev/null http://localhost:8642/health 2>/dev/null; then
    echo "   ✅ Hermes Gateway 运行中"
else
    echo "   ⚠️  Hermes Gateway 未检测到，尝试启动..."
    hermes gateway start 2>/dev/null || echo "   ⚠️  请手动启动: hermes gateway start"
fi

# 检查 API_SERVER_KEY
if grep -q "^API_SERVER_KEY=" "$HOME/.hermes/.env" 2>/dev/null; then
    echo "   ✅ API_SERVER_KEY 已配置"
else
    echo "   ⚠️  API_SERVER_KEY 未配置"
    echo "   请在 ~/.hermes/.env 中添加: API_SERVER_KEY=<your-key>"
    echo "   密钥来源: ~/.hermes/config.yaml → platforms.api_server.extra.key"
fi

echo ""

# ── 1. 部署语音端 ──
echo "🎤 部署语音端..."
mkdir -p "$BABATA_DIR/build/BaBaTa.app/Contents/MacOS"
mkdir -p "$BABATA_DIR/build/BaBaTa.app/Contents/Resources"

cp "$SCRIPT_DIR/babata-voice/BaBaTa.swift" "$BABATA_DIR/"
cp "$SCRIPT_DIR/babata-voice/Package.swift" "$BABATA_DIR/"

# 写入 Info.plist
cat > "$BABATA_DIR/build/BaBaTa.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>BaBaTa</string>
    <key>CFBundleDisplayName</key>
    <string>巴巴塔</string>
    <key>CFBundleIdentifier</key>
    <string>com.babata.widget</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>BaBaTa</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>BaBaTa 需要麦克风进行语音输入</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>BaBaTa 需要语音识别来理解你的指令</string>
</dict>
</plist>
PLIST

# 编译
echo "   编译中..."
cd "$BABATA_DIR"
swiftc -o build/BaBaTaApp \
    -framework SwiftUI -framework AVFoundation \
    -framework Speech -framework AppKit -lsqlite3 \
    -parse-as-library BaBaTa.swift 2>&1

if [ $? -eq 0 ]; then
    cp build/BaBaTaApp build/BaBaTa.app/Contents/MacOS/BaBaTa
    echo "   ✅ 语音端编译成功"
else
    echo "   ❌ 语音端编译失败"
    exit 1
fi

echo ""

# ── 2. 部署网页客户端 ──
echo "🌐 部署网页客户端..."
mkdir -p "$CLIENT_DIR/static"

cp "$SCRIPT_DIR/babata-client/server.py" "$CLIENT_DIR/"
cp "$SCRIPT_DIR/babata-client/static/index.html" "$CLIENT_DIR/static/"

echo "   ✅ 网页客户端部署完成"

echo ""

# ── 3. 部署桌面启动器 ──
echo "🚀 部署桌面启动器..."

mkdir -p "$LAUNCHER_DIR"
cp "$SCRIPT_DIR/babata-launcher/make_icon.py" "$LAUNCHER_DIR/"

# 生成图标
cd "$LAUNCHER_DIR"
python3 make_icon.py 2>/dev/null || echo "   ⚠️  图标生成跳过（需要 Pillow: pip3 install Pillow）"

# 构建 .app
mkdir -p "$DESKTOP_APP/Contents/MacOS"
mkdir -p "$DESKTOP_APP/Contents/Resources"

cp "$SCRIPT_DIR/babata-launcher/launch.sh" "$DESKTOP_APP/Contents/MacOS/BaBaTaLauncher"
chmod +x "$DESKTOP_APP/Contents/MacOS/BaBaTaLauncher"
cp "$SCRIPT_DIR/babata-launcher/Info.plist" "$DESKTOP_APP/Contents/"

# 复制图标（如果生成了）
if [ -f "$LAUNCHER_DIR/AppIcon.icns" ]; then
    cp "$LAUNCHER_DIR/AppIcon.icns" "$DESKTOP_APP/Contents/Resources/"
elif [ -f "$LAUNCHER_DIR/BaBaTaLauncher.app/Contents/Resources/AppIcon.icns" ]; then
    cp "$LAUNCHER_DIR/BaBaTaLauncher.app/Contents/Resources/AppIcon.icns" "$DESKTOP_APP/Contents/Resources/"
fi

echo "   ✅ 桌面启动器部署完成"

echo ""

# ── 4. 创建会话持久化目录 ──
mkdir -p "$HOME/.hermes-web-ui"

# ── 完成 ──
echo "====================="
echo "✅ 部署完成!"
echo ""
echo "📂 文件位置:"
echo "   语音端:  $BABATA_DIR/build/BaBaTa.app"
echo "   网页端:  $CLIENT_DIR/server.py"
echo "   启动器:  $DESKTOP_APP"
echo ""
echo "🚀 启动方式:"
echo "   方式1: 双击桌面 BaBaTa 图标（一键启动全部）"
echo "   方式2: 手动启动"
echo "     # 先启动网页客户端"
echo "     cd $CLIENT_DIR && python3 server.py 8650 &"
echo "     # 再启动语音端"
echo "     open $BABATA_DIR/build/BaBaTa.app"
echo "     # 打开网页"
echo "     open http://localhost:8650"
echo ""
