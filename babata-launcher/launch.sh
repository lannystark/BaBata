#!/bin/bash
# BaBaTa Launcher — 一键启动语音端 + 网页客户端
set -e

BABATA_DIR="$HOME/Projects/BaBaTa"
CLIENT_DIR="$HOME/Projects/BaBaTaClient"
CLIENT_PORT=8650
LOG_DIR="$HOME/.hermes-web-ui/logs"

mkdir -p "$LOG_DIR"

# ── 1. 启动 BaBaTa Client（如果未运行）──
if ! lsof -i :$CLIENT_PORT -sTCP:LISTEN >/dev/null 2>&1; then
    echo "[BaBaTa] 启动网页客户端 (port $CLIENT_PORT)..."
    cd "$CLIENT_DIR"
    nohup python3 server.py $CLIENT_PORT >> "$LOG_DIR/babata-client.log" 2>&1 &
    CLIENT_PID=$!
    echo "[BaBaTa] Client PID: $CLIENT_PID"

    # 等待端口就绪
    for i in $(seq 1 15); do
        if curl -s -o /dev/null "http://localhost:$CLIENT_PORT/api/status" 2>/dev/null; then
            echo "[BaBaTa] 网页客户端就绪"
            break
        fi
        sleep 0.5
    done
else
    echo "[BaBaTa] 网页客户端已在运行"
fi

# ── 2. 打开网页客户端 ──
open "http://localhost:$CLIENT_PORT"

# ── 3. 启动 BaBaTa 语音端 ──
if ! pgrep -f "BaBaTa.app/Contents/MacOS/BaBaTa" >/dev/null 2>&1; then
    echo "[BaBaTa] 启动语音端..."
    open "$BABATA_DIR/build/BaBaTa.app"
else
    echo "[BaBaTa] 语音端已在运行"
fi

echo "[BaBaTa] 🌟 全部启动完成!"
