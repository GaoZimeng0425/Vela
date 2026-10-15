# VoiceOS 0.1.38 逆向调研报告

> 调研时间:2026-10-15。对象:`/Applications/VoiceOS.app`(WakoAI Inc.,v0.1.38)。
> 产物:`research/main.decoded.js`(11 万行,字符串已还原的反混淆主进程源码)、`research/gesture-code.js`(圈选手势识别算法提取件)、`research/decode-strings.mjs`(字符串表解码脚本,可复现)。
> 完整 asar 解包(236MB)未入库,可随时重新提取:`npx @electron/asar extract /Applications/VoiceOS.app/Contents/Resources/app.asar <dir>`。

## 一句话结论

VoiceOS 是一个"语音驱动的 macOS 代理":按住快捷键说话,云端 LLM 决策,本地执行。操控电脑靠一套自研 Rust 辅助程序矩阵(CGEvent 注入 + Accessibility 读取),不是截图点点点;它还能反向驱动 ChatGPT/Codex/Manus/Grok 等 AI 桌面应用(CDP 注入、私有管道、凭据逆向)。

## 架构:云端大脑 + 本地手脚

```
麦克风(Rust microphone-capture, PCM16/16kHz)
   ↓
AgentInputService 采集上下文:截图 + 光标区截图 + Accessibility 树 + 选中文本
   ↓  ConnectRPC (voiceos.VoiceOSService / AgentStream)
api.voiceos.com  ←— LLM 决策在服务端,本地不跑模型
   ↓  返回 tool_name + args_json
McpClientManager.executeTool() 本地分发执行
   ↓  结果经 AgentMcpToolResult 回传;高危操作走 AgentConfirmAction 确认
Rust helper 执行实际动作(打字/点击/读屏/开 App…)
```

- 三种模式:Dictate(按住 `fn`,听写直插焦点输入框)、Write(从选中文本进入,改写/翻译)、Agent(按住 `⌃⌥`,完整代理);免提 `fn+Space`(≤5min,唤醒词 "VoiceOS")
- 转写:Deepgram nova-3 实时 WS(token 由自家服务代理签发),无本地 ASR
- 认证 Supabase;遥测 PostHog + Sentry;工具目录服务端下发,本地 `LocalToolCatalog` 只做指纹缓存
- 手机遥控:WebSocket(move/scroll/click),相对位移 + 加速度曲线 + 屏幕边界钳制(main.decoded.js L111560 起)
- UI:刘海(notch)小窗 + 悬浮药丸;`native/window_corners.node` 用 AppKit 私有方法 `_setCornerRadius:` 做圆角

## 操控电脑的分层

JS 决策/调度层 → **12 个 Rust 辅助程序**(`Contents/Resources/binaries/`,universal Mach-O,cargo 构建)→ 系统 API。TCC 权限全部落在 helper 进程上,Electron 主进程不需要辅助功能权限。

### 动作输出:text-injector(最核心)

- 常驻模式 `text-injector --ipc`,stdin/stdout 按行交换 JSON(字段 `id, command, delayMs, text, html, x, y, dy, gesture, combo`),失败回退一次性 CLI
- 打字 = 写 NSPasteboard(支持 html 保链接)→ CGEvent 合成 `Cmd+V`;粘贴板打 `org.nspasteboard.ConcealedType/TransientType` 标记防剪贴板管理器记录隐私
- 命令集:paste / type-char / press-enter / submit(combo)/ select-all / delete / mouse-move(x,y)/ click / scroll(dy)/ system-gesture
- Windows 走 VK 虚拟键码(曾用 PowerShell keybd_event 被杀软误报,注释 VOS-763)
- JS 侧:CJK 终端补尾空格、粘贴确认回执、重试 + 焦点追踪(main.decoded.js L66324 TextInserter)

### 输入监听:keyboard-listener

- CGEventTap 全局监听 keydown/keyup/鼠标/滚轮 + Carbon 热键
- IPC:register_hotkeys / get_modifier_state / set_recording_block_keys / fn_passthrough
- 检测 Secure Input(密码框),有 tap 延迟统计与自动重挂

### 屏幕理解(输入侧)

| Helper | 机制 |
|---|---|
| selection-reader | 先 AX API(`AXFocusedUIElement→AXSelectedTextRange`),终端等失败场景回退合成 Cmd+C 读剪贴板 |
| focused-element-reader | AXObserver 守护进程:焦点元素/窗口变化追踪,输出 input-map(`--input-map-focused`) |
| window-text-reader | 遍历 AXUIElement 树读窗口文本 |
| app-observer | NSWorkspace 通知(前台切换/启动),可按 bundleId 拉起应用 |
| 截图(进程内) | Electron desktopCapturer(`captureFullScreenForAI` 等);DrawingOverlay 手势圈选截图 |

### 系统数据访问

Calendar/Reminders 各自 Rust helper(EventKit);Apple Music 走嵌套 `VoiceOS Music.app`(Swift,MusicKit,官方 API `me/library/playlists`);Spotify 纯 AppleScript;iMessage/Mail/Notes/Finder 进程内实现(chat.db、Mail SQLite、NoteStore、Spotlight)。

## 驱动其他 AI 应用(四条路线)

1. **ChatGPT**:托管浏览器——带 `--disable-blink-features=AutomationControlled` 的 Chrome 独立 profile,CDP `Runtime.evaluate` 注入 JS;CSS 选择器从服务端 `/integrations/chatgpt/selectors` 动态下发
2. **Codex**:私有 IPC(`~/.codex/desktop/ipc.sock`、`app-server-control.sock`),读 `~/.codex/.codex-global-state.json` 登录态;自述用 Codex 的 "private app-server transport"
3. **Manus**:`open -a Manus --args --remote-debugging-port=…` 开调试端口,CDP 注入读 `window.desktopAuthStorage.getToken()` 拿令牌调其私有 API
4. **Grok Bot**:`security find-generic-password` 取 Chromium Safe Storage 密钥,PBKDF2+AES 解出 Bearer token 直连 `*.cursorvm.com`

Claude Code 只读同步(解析 `~/.claude/projects`);coding 工具(dispatch_claude_code/dispatch_codex)直接 spawn 本地 CLI。

## 工具体系与集成框架

- 服务端 catalog + 本地"custom MCP"工具(前缀 `custom_mcp_voiceos*_`);执行前后 definitionHash 校验防漂移(L61630)
- 一个集成 = `voiceos.integration.json` manifest(权限、网络域名白名单、密钥偏好)+ 本地 MCP server(`bun server.ts`,内置 bun 运行时);bundled:manus(api.manus.ai)、grokbot(*.cursorvm.com)
- 云端 Composio 目录(Slack/Gmail/Jira/Notion 等)
- SchedulingEngine:SQLite 持久化定时任务,monitor/reply_watch 轮询(gmail/outlook/applemail/imessage/slack 新消息)

## 圈选手势(DrawingOverlay)——重点机制

主进程类 `DrawingOverlayService`(L80861–82320),渲染层算法提取件见 `research/gesture-code.js`。

### 交互链

```
按住 ⌃⌥ → beginSession(每屏一个鼠标穿透透明覆盖窗 + 8ms 光标泵)
  → 激活确认后 commitSession(武装:移动监视/前台切换监视/语音 tee)
  → 移动光标即画(纯光标轨迹,零按键;≥阈值像素防误触)
  → 手势闭合瞬间:冻结裁剪截图 + AX 多数投票识别被圈窗口 + 干净截图
  → 松手:__exportInk() 导出笔迹 PNG → 合成到干净截图 → 随语音上行
```

### 手势判定(gDetect,实时逐点)

- 缓冲:3px 抽稀、5 秒滑窗、≤1600 点、触发后 900ms 冷却
- **闭合环(kind: "circle",方块也算)**:回扫累计转角 ≥338°(5.9 rad)且当前点回到早先点的容差内(对角线×14%,钳位 26–110px);单次急转 ≥120°(2.1 rad)折断回扫;圈数上限 2π+0.5;单跳 >140px 切断;对角线 ≥36px、≥12 点
- **涂鸦(kind: "scribble")**:最近 2.2s 内 ≥4 次 ≥120° 急转 + 路径 ≥110px + 路径/对角线 ≥2.2
- 正常移动:两者不满足 → 只画会消散的拖尾(透明度按时间三次方衰减,3s 溶解)
- 拖拽:鼠标按下 → 缓冲区清零("dragging must stay CLEAR")
- 通信:渲染层改 `document.title`(`gesture:序号:几何:类型`)通知主进程(contextIsolation 下的信道);徽章烙进图角——"The model is told 'the badge in the corner of Screenshot N reads N'"
- `[img N]` 标记按"圈的时刻÷总说话时长"插入语音转写(main.decoded.js L72308 insertGestureMarkers)——语音与手势时间对齐

### 时序正确性(截图锚定在手势瞬间)

- 每笔的裁剪图在**手势闭合瞬间冻结**(badge.data,JPEG q92,优先按识别窗口边界裁剪,找不到窗口按圈选框+140px)
- 前台应用切换 → `captureContextRevision++` + 帧标 stale(app-observer 粒度为**应用级**,同应用内窗口遮挡不触发)
- 手势时帧 stale/超龄(普通 1.5s,macOS 按住时 4s)→ 先重拍再裁剪;**"圈 A → 点击 B 切前台 → 再圈 B"是显式设计的主路径**:点击=世界切换信号,两笔各自冻结互不污染
- 已知失真:全屏合成图只有一张(最后一帧为底),旧墨迹漂在新内容上;逐笔 badge 冻结图才是权威

## 隐私与安全观察

- 上行内容:麦克风音频、截图、Accessibility 树、选中文本(本质使然,值得知情)
- 良好:concealed pasteboard、Secure Input 检测、definitionHash 校验、确认门控、域名白名单
- 激进:对 Manus/Grok 的凭据提取式集成(读别的应用 KeyChain 密钥再解密)= 会话劫持,依赖对方不轮换凭据

## 关键常量速查

| 常量 | 值 | 含义 |
|---|---|---|
| `GESTURE_FRAME_MAX_AGE_MS` | 1500 | 干净帧最大年龄(hands-free/Windows) |
| `GESTURE_FRAME_HELD_MAX_AGE_MS` | 4000 | macOS 按住快捷键时的帧年龄上限 |
| `GESTURE_SHOT_WAIT_MS` | 1500 | 手势等待截图上限 |
| `COLLECT_MAX_AGE_MS` / `COLLECT_WAIT_MS` | 30000 / 2500 | 会话收集窗口 |
| `GESTURE_REGION_PAD_PX` | 140 | 无窗口识别时的裁剪边距 |
| `ARM_TRAVEL`(渲染层) | 4px | 防幻影事件武装阈值 |
| `MAX_GESTURE_SHOTS` | 8 | 每会话笔数上限(超出红墨抖动拒绝) |

## 复现指南

```bash
# 解包 asar
npx -y @electron/asar extract /Applications/VoiceOS.app/Contents/Resources/app.asar extracted
# 美化 + 反混淆(webcrack)后,用 research/decode-strings.mjs 还原字符串表
# (decode 脚本从 webcrack 产物中提取字符串数组/查表函数/旋转 IIFE,沙箱求值后回写)
```

行号引用均指 `research/main.decoded.js`。
