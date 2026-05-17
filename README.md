# BaBaTa 🌟

macOS 桌面语音助手，基于 [Hermes Agent](https://github.com/nousresearch/hermes-agent)。灵感来自《吞噬星空》角色「巴巴塔」。

一个悬浮在屏幕顶部的 Dynamic Island 风格语音组件，支持语音唤醒、语音输入、AI 对话、语音播报。
<img width="771" height="285" alt="截屏2026-05-17 11 45 53" src="https://github.com/user-attachments/assets/d83c72de-4d44-4eec-85f0-c5b6ccab6dd1" />

## 一键部署

```bash
git clone https://github.com/<your-username>/babata.git
cd babata
bash install.sh
```

部署完成后，双击桌面 **BaBaTa** 图标即可启动全部组件。

### 前置要求

1. **macOS 13+** (Intel / Apple Silicon)
2. **Xcode Command Line Tools** — `xcode-select --install`
3. **Python 3.8+**
4. **Hermes Agent** 已安装 — [安装文档](https://hermes-agent.nousresearch.com/docs)

### 首次配置

确保 Hermes Gateway 已启动并配置了 API Key：

```bash
# 启动 Gateway
hermes gateway start

# 从 config.yaml 读取 API Key 并写入 .env
# (install.sh 会检测，但需手动配置)
grep "key:" ~/.hermes/config.yaml
# 将 key 值写入 ~/.hermes/.env:
# API_SERVER_KEY=<从 config.yaml 复制的 key>
```

macOS 辅助功能权限：首次运行语音端时，系统会弹出麦克风和语音识别授权，需允许。

## 架构

```
┌─────────────────┐     ┌──────────────────┐     ┌─────────────────┐
│  BaBaTa Voice    │────▶│  Hermes Gateway   │────▶│  Hermes Agent   │
│  (Swift 悬浮组件) │     │  (8642 REST API)  │     │  (LLM + Tools)  │
└─────────────────┘     └──────────────────┘     └─────────────────┘
                               │
                               │  state.db (SQLite)
                               │
┌─────────────────┐            │
│  BaBaTa Client   │◀───────────┘
│  (Python + HTML)  │     直接读 state.db
│  (8650 Web UI)    │     + Gateway API 代理
└─────────────────┘

┌─────────────────┐
│  BaBaTa Launcher  │  一键启动语音 + 网页
│  (桌面图标 .app)    │
└─────────────────┘
```

**核心设计**：语音端和网页客户端共享同一个 `state.db` 数据库和同一个 Gateway API 会话，不存在数据不同步问题。

## 组件

### babata-voice/

Swift 单文件 macOS 悬浮应用，Dynamic Island 风格。

- 语音唤醒词：「巴巴塔」
- 状态流转：idle → awakeListening → listening → thinking → speaking
- 动画：WaveformBarsView(语音波)、SpinnerArcView(思考)、PulseRingView(唤醒)
- Session 持久化：重启后恢复同一会话，点"新建会话"才重置
- 菜单栏托盘：显示/隐藏、打开客户端、新建会话、重启、退出

```bash
# 手动编译
swiftc -o BaBaTaApp \
  -framework SwiftUI -framework AVFoundation \
  -framework Speech -framework AppKit -lsqlite3 \
  -parse-as-library BaBaTa.swift
```

### babata-client/

Python 轻量 Web 客户端，零外部依赖（纯标准库）。

- 直接读取 Hermes `state.db`，与语音端共享同一数据库
- 服务端持有 Gateway API Key，前端不暴露
- 会话列表 + 消息查看 + 文字输入发送
- 5 秒自动刷新
- 可选密码认证（`BABATA_PASSWORD` 环境变量）

```bash
# 启动
python3 server.py 8650

# 带密码
BABATA_PASSWORD=mypassword python3 server.py 8650
```

访问 http://localhost:8650

### babata-launcher/

macOS 桌面图标，双击一键启动全部组件。

- 检查并启动 BaBaTa Client（8650 端口）
- 检查并启动 BaBaTa Voice
- 自动打开浏览器
- 已运行的组件不会重复启动

```bash
# 生成图标（可选，需要 Pillow）
pip3 install Pillow
python3 make_icon.py

# 手动构建 .app
mkdir -p BaBaTa.app/Contents/MacOS
mkdir -p BaBaTa.app/Contents/Resources
cp launch.sh BaBaTa.app/Contents/MacOS/BaBaTaLauncher
cp Info.plist BaBaTa.app/Contents/
cp AppIcon.icns BaBaTa.app/Contents/Resources/
chmod +x BaBaTa.app/Contents/MacOS/BaBaTaLauncher
```

## 配置

| 文件 | 用途 |
|------|------|
| `~/.hermes/.env` | `API_SERVER_KEY` — Gateway 认证密钥 |
| `~/.hermes/config.yaml` | Gateway 端口、模型等 |
| `~/.hermes/state.db` | 会话和消息数据库 |
| `~/.hermes-web-ui/.babata-session` | 当前持久化 Session ID |

## 开发

本项目 fork 自 HermesVoiceWidget，保留了原始项目的语音识别和 UI 框架，新增了：

- 会话持久化（跨重启保持同一会话）
- 专属 Web 客户端（替代 Hermes WebUI，直接共享 state.db）
- 一键启动器

## License

MIT
