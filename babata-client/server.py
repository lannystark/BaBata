#!/usr/bin/env python3
"""
BaBaTa Web Client — 巴巴塔专属交互客户端

直接读取 Hermes state.db，代理 Gateway API，无需 WebSocket。
与 BaBaTa 语音组件共享同一个数据库和会话。
"""

import json
import os
import re
import signal
import sqlite3
import sys
import urllib.parse
import urllib.request
import urllib.error
from http.server import HTTPServer, BaseHTTPRequestHandler
from pathlib import Path

# ── 配置 ──────────────────────────────────────────────
HERMES_HOME = Path(os.environ.get("HERMES_HOME", Path.home() / ".hermes"))
STATE_DB = HERMES_HOME / "state.db"
BABATA_SESSION_FILE = Path.home() / ".hermes-web-ui" / ".babata-session"
STATIC_DIR = Path(__file__).parent / "static"

GATEWAY_HOST = os.environ.get("GATEWAY_HOST", "127.0.0.1")
GATEWAY_PORT = int(os.environ.get("GATEWAY_PORT", "8642"))
GATEWAY_URL = f"http://{GATEWAY_HOST}:{GATEWAY_PORT}"

# 从 .env 读取 API key
def load_api_key():
    env_path = HERMES_HOME / ".env"
    if not env_path.exists():
        return None
    with open(env_path, "r") as f:
        for line in f:
            line = line.strip()
            if line.startswith("API_SERVER_KEY="):
                val = line.split("=", 1)[1].strip().strip('"').strip("'")
                return val if val else None
    return None

API_KEY = load_api_key()

# 客户端自身认证密码
AUTH_PASSWORD = os.environ.get("BABATA_PASSWORD", "")

# ── 数据库读取 ─────────────────────────────────────────
def get_db():
    db = sqlite3.connect(str(STATE_DB))
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA busy_timeout=3000")
    return db


def list_sessions(limit=50, offset=0):
    """列出 BaBaTa 相关会话（source='api_server'）"""
    db = get_db()
    try:
        rows = db.execute("""
            SELECT id, source, model, title, message_count,
                   started_at, ended_at, input_tokens, output_tokens
            FROM sessions
            WHERE source = 'api_server'
            ORDER BY started_at DESC
            LIMIT ? OFFSET ?
        """, (limit, offset)).fetchall()
        return [dict(r) for r in rows]
    finally:
        db.close()


def get_session_messages(session_id):
    """获取指定会话的消息列表"""
    db = get_db()
    try:
        rows = db.execute("""
            SELECT id, role, content, tool_call_id, tool_name,
                   timestamp, finish_reason, reasoning_content
            FROM messages
            WHERE session_id = ?
            ORDER BY timestamp ASC, id ASC
        """, (session_id,)).fetchall()
        return [dict(r) for r in rows]
    finally:
        db.close()


def get_session_info(session_id):
    """获取单个会话信息"""
    db = get_db()
    try:
        row = db.execute("""
            SELECT id, source, model, title, message_count,
                   started_at, ended_at, input_tokens, output_tokens
            FROM sessions WHERE id = ?
        """, (session_id,)).fetchone()
        return dict(row) if row else None
    finally:
        db.close()


def get_babata_session_id():
    """读取 BaBaTa 当前持久化的 session ID"""
    try:
        if BABATA_SESSION_FILE.exists():
            return BABATA_SESSION_FILE.read_text().strip()
    except Exception:
        pass
    return None


# ── Gateway API 代理 ──────────────────────────────────
def gateway_chat(session_id, message, model="hermes-agent"):
    """向 Gateway 发送聊天请求"""
    url = f"{GATEWAY_URL}/v1/chat/completions"
    headers = {
        "Content-Type": "application/json",
    }
    if API_KEY:
        headers["Authorization"] = f"Bearer {API_KEY}"
    headers["X-Hermes-Session-Id"] = session_id

    payload = {
        "model": model,
        "messages": [{"role": "user", "content": message}],
        "stream": False,
    }

    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )

    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            body = resp.read().decode("utf-8")
            return json.loads(body), None
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        return None, f"HTTP {e.code}: {body[:200]}"
    except Exception as e:
        return None, str(e)


# ── HTTP 处理器 ───────────────────────────────────────
class BaBaTaHandler(BaseHTTPRequestHandler):
    # 静态文件 MIME 映射
    MIME = {
        ".html": "text/html; charset=utf-8",
        ".css": "text/css; charset=utf-8",
        ".js": "application/javascript; charset=utf-8",
        ".json": "application/json; charset=utf-8",
        ".png": "image/png",
        ".svg": "image/svg+xml",
    }

    def log_message(self, fmt, *args):
        # 简化日志
        pass

    def send_json(self, data, status=200):
        body = json.dumps(data, ensure_ascii=False, default=str).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", len(body))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def send_error_json(self, message, status=400):
        self.send_json({"error": message}, status)

    def check_auth(self):
        """检查客户端认证（如果配置了密码）"""
        if not AUTH_PASSWORD:
            return True
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            return auth[7:] == AUTH_PASSWORD
        # 也检查 cookie
        cookie = self.headers.get("Cookie", "")
        if f"babata_token={AUTH_PASSWORD}" in cookie:
            return True
        return False

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization")
        self.end_headers()

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path

        # API 路由
        if path == "/api/sessions":
            if not self.check_auth():
                self.send_error_json("Unauthorized", 401)
                return
            limit = int(urllib.parse.parse_qs(self.path).get("limit", [50])[0])
            offset = int(urllib.parse.parse_qs(self.path).get("offset", [0])[0])
            sessions = list_sessions(limit, offset)
            babata_sid = get_babata_session_id()
            self.send_json({"sessions": sessions, "babata_session_id": babata_sid})
            return

        if path.startswith("/api/sessions/") and path.endswith("/messages"):
            if not self.check_auth():
                self.send_error_json("Unauthorized", 401)
                return
            sid = path.split("/api/sessions/")[1].rstrip("/messages")
            info = get_session_info(sid)
            if not info:
                self.send_error_json("Session not found", 404)
                return
            messages = get_session_messages(sid)
            self.send_json({"session": info, "messages": messages})
            return

        if path == "/api/babata-session":
            if not self.check_auth():
                self.send_error_json("Unauthorized", 401)
                return
            sid = get_babata_session_id()
            info = get_session_info(sid) if sid else None
            self.send_json({"session_id": sid, "session": info})
            return

        if path == "/api/status":
            self.send_json({
                "gateway_url": GATEWAY_URL,
                "has_api_key": bool(API_KEY),
                "babata_session_file": str(BABATA_SESSION_FILE),
                "auth_enabled": bool(AUTH_PASSWORD),
            })
            return

        if path == "/api/auth/check":
            ok = self.check_auth()
            self.send_json({"authenticated": ok})
            return

        # 静态文件
        if path == "/":
            path = "/index.html"
        file_path = STATIC_DIR / path.lstrip("/")
        if file_path.exists() and file_path.is_file():
            ext = file_path.suffix
            mime = self.MIME.get(ext, "application/octet-stream")
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", file_path.stat().st_size)
            self.end_headers()
            with open(file_path, "rb") as f:
                self.wfile.write(f.read())
            return

        self.send_error(404)

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path

        if path == "/api/auth/login":
            content_len = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(content_len).decode("utf-8"))
            password = body.get("password", "")
            if AUTH_PASSWORD and password == AUTH_PASSWORD:
                self.send_json({"ok": True, "token": AUTH_PASSWORD})
            elif not AUTH_PASSWORD:
                self.send_json({"ok": True, "token": ""})
            else:
                self.send_json({"ok": False, "error": "密码错误"}, 401)
            return

        if path == "/api/chat":
            if not self.check_auth():
                self.send_error_json("Unauthorized", 401)
                return
            content_len = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(content_len).decode("utf-8"))
            session_id = body.get("session_id", "")
            message = body.get("message", "")
            model = body.get("model", "hermes-agent")

            if not session_id:
                self.send_error_json("session_id is required")
                return
            if not message:
                self.send_error_json("message is required")
                return

            result, error = gateway_chat(session_id, message, model)
            if error:
                self.send_error_json(error, 502)
                return
            self.send_json(result)
            return

        if path == "/api/new-session":
            if not self.check_auth():
                self.send_error_json("Unauthorized", 401)
                return
            import random, string
            new_id = ''.join(random.choices(string.ascii_lowercase + string.digits, k=13))
            # 更新 BaBaTa session 文件
            BABATA_SESSION_FILE.parent.mkdir(parents=True, exist_ok=True)
            BABATA_SESSION_FILE.write_text(new_id)
            self.send_json({"ok": True, "session_id": new_id})
            return

        self.send_error(404)


# ── 启动 ──────────────────────────────────────────────
def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8650
    host = "127.0.0.1"

    server = HTTPServer((host, port), BaBaTaHandler)

    def shutdown(sig, frame):
        print("\n[BaBaTa] 正在关闭...")
        server.server_close()
        sys.exit(0)

    signal.signal(signal.SIGINT, shutdown)
    signal.signal(signal.SIGTERM, shutdown)

    print(f"[BaBaTa] 🌟 巴巴塔客户端启动!")
    print(f"[BaBaTa] Gateway: {GATEWAY_URL}")
    print(f"[BaBaTa] API Key: {'已配置 ✅' if API_KEY else '未配置 ❌'}")
    print(f"[BaBaTa] State DB: {STATE_DB}")
    print(f"[BaBaTa] BaBaTa Session: {get_babata_session_id() or '未设置'}")
    print(f"[BaBaTa] 访问: http://localhost:{port}")

    server.serve_forever()


if __name__ == "__main__":
    main()
