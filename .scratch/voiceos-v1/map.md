# Wayfinder Map: 自建 VoiceOS v1

> **状态:✅ 收工(2026-10-16)。01–11 全部 resolved。** 产物 = `.scratch/voiceos-v1/spec.md` + `docs/adr/0001–0010`;下一步 `/implement-spec` 按 M1(听写)→M2(Agent)→M3(手势)→M4(打磨)开工。

## Destination

一份可开工的 v1 规格(`.scratch/voiceos-v1/spec.md`):全部架构决策锁定并 ADR 化、模块划分与适配器接口清晰、每模块有验收标准,达到可以直接 `/implement-spec` 的程度。范围 = 听写 + Agent 操控 + 圈选手势 + 原生 TTS 回述,单用户日用。

## Notes

- 域:语音驱动的 macOS 代理。必读背景:`docs/research/voiceos-analysis.md`(原版 0.1.38 逆向报告),产物 `research/main.decoded.js`、`research/gesture-code.js`(手势算法提取件)。
- 立场:**参考机制,不复刻架构**。原版 Electron + Rust helper 矩阵不复刻。
- 技术栈(已定):**Swift + SwiftUI**,单进程起步(TCC 权限落主 app;「何时该拆 helper」的触发条件在 spec 阶段 ADR 化)。
- **架构铁律(用户拍板)**:每个能力 = 独立模块,高内聚低耦合;能力边界(ASR / TTS / LLM / 文本注入 / 截图 / …)一律走适配器协议,换实现只改一个模块。spec 阶段 ADR 化。
- TTS(已定):v1 用原生 AVSpeechSynthesizer,走统一适配器接口,方便以后换云端音色。
- 环境基线(已定):只支持作者本人机器(最新 macOS,arm64),可用最新 API(ScreenCaptureKit 全家桶);验收以**中英混合语音**为基准。
- spec 铺设顺序:大脑→操控→手势,UI 穿插跟随;ticket 编号即优先级。
- 各票技能:决策票用 grilling + domain-modeling;原型票用 prototype;调研票用 research。
- 本图铺图会话敲定的范围性结论(Swift/SwiftUI、单进程、适配器铁律、四大支柱取舍)记录在本 Notes 与 Destination,不再入 Decisions so far;该区只收 resolved ticket。

## Decisions so far

- [01 LLM 大脑路线](issues/01-llm-brain-route.md):原生 Swift agent loop 直连 API,手写薄客户端不引 SDK;LLMClient 适配器协议 + Anthropic/OpenAI 兼容/Mock 三实现已落地(spike: `spikes/agent-loop/`),**真机实测双端点通过**(GLM coding 端点含并行工具调用;套餐 key 亦可用 Anthropic 兼容端点);用户确认两端点均计套餐积分 → 双协议任选;模型 glm-5.3(文本)/glm-5.3-flash(视觉,截图轮走它)。
- [04 上下文打包](issues/04-context-packaging.md):上下文包 = 每轮重采(整屏截图 ≤1600px JPEG85 + 焦点窗口 AX 摘要 ≤6K 字符 + 选中文本 ≤2K + 环境四件套);**全程 glm-5.3-flash**(每轮带图,无混合路由);超预算裁剪顺序 = 压 AX→截断→丢选中,图永不裁;不做 Cmd+C 选中回退。
- [05 工具协议](issues/05-tool-protocol.md):provider 原生 tool-use(沿用 01 spike 的 ToolSchema/AgentTool/ToolRegistry),v1 不引 MCP(将来 MCPToolAdapter 桥接,进雾);v1 九工具(type_text/press_key/click/move_mouse/scroll/select_all/delete_selection/open_app/read_window_text);ToolResult 纯文本 ≤2K;schema 带 risk{safe,confirm} 字段喂 09;definitionHash 删除(全本地内置无漂移源)。
- [06 文本注入 spike](issues/06-text-injection-spike.md):注入可行且已实测——主路线 **AX 直写**(kAXSelectedText→kAXValue+before/after 防假成功),回落 ⌘V(**hidSystemState+cghidEventTap 配方**,session tap 本机全灭),再回落逐字符 keyboardSetUnicodeString;macOS 27 权限名「设备控制和数据访问」;配方移植自用户自己的 NemoNoise TextInjector。spike:`spikes/text-injector/`。
- [07 UI 形态](issues/07-ui-surfaces.md):menu bar(MenuBarExtra)+ **状态浮窗单窗多态**(听写→思考→执行→播报;NSPanel nonactivating/floating/canJoinAllSpaces/fullScreenAuxiliary,锚主屏底部中央);执行行=工具名+参数摘要、最近 3 条滚动、失败标红;会话结束 5s 淡出、热键重按=打断;刘海窗/悬浮药丸砍掉;键盘放行 nice-to-have。术语「状态浮窗」已入 CONTEXT.md。
- [09 确认门控](issues/09-confirmation-gating.md):默认直通 + 规则表触发 confirm(终端 enter/⌘Q 两条初版规则;delete_selection 直通);会话内同类自动放行、松手重置;确认=状态浮窗放行按钮+30s 超时取消;risk 字段留作静态兜底,规则表为独立前置检查模块。
- [10 冻结截图管线](issues/10-gesture-freeze-pipeline.md):端到端打通并验证对齐(spike `spikes/gesture-capture/` 含 `--selftest` 自验);用户报的「视觉偏差」根因 = **CGContext 翻转后 draw(CGImage) 内容 180° 颠倒**(像素实验实锤),修法 = 不翻转 CTM、墨迹坐标 `y_up = outH − y_topdown` 一次性换算;badge 整体 NSImage 预渲染贴左上角;**TCC 关键结论:CLI 二进制的 SCK 归因宿主终端,Terminal.app 录屏授权原为拒绝态已打开**(有拒绝记录永不弹窗只能手动开);scale 实测不可假设 @2x;简化项(热帧缓存/帧年龄/AX 多数投票/MAX_SHOTS)进 spec 验收标准。
- [11 写 v1 规格](issues/11-write-v1-spec.md):**产出 `.scratch/voiceos-v1/spec.md` + `docs/adr/0001–0010`,本图收工**。14 模块(职责/协议签名/验收标准),里程碑 M1 听写→M2 Agent→M3 手势→M4 打磨;下一步 `/implement-spec` 以 spec 为输入开工。
- [08 gDetect 手感原型](issues/08-gesture-feel-prototype.md):算法移植完成(GestureCore,4/4 单测),**真机手感验证通过,默认参数沿用原版值**;渲染对齐原版语义(封口圈+badge 编号+8 笔红墨拒绝+时间三次方彗尾);spike 粗糙点(覆盖窗常驻挡屏、退出依赖焦点)真版由「会话期间临时窗+热键统一拆除」解决,写进 spec。spike:`spikes/gesture-overlay/`。
- [02 ASR 选型](issues/02-asr-selection.md):本地混合——按住期间 SpeechAnalyzer(zh-CN)实时上屏,松手 whisper.cpp large-v3-turbo 全量重解码出终稿;云端 code-switching 模型均不含中文故排除;首字 ≤300ms / 终稿 ≤1s。
- [03 热键与 CGEventTap 可行性](issues/03-hotkey-eventtap-feasibility.md):fn 有条件可行——双路监听 flagsChanged(keycode 63)+ keyDown(0xB3/179)去重即原版机制,吞 fn 需系统设置「🌐键→无操作」兜底;方案:按住 fn 说话 + ⌃⌥ 兜底 + 免提 ⌘⌥Space 双注册,需 tap watchdog/防自环/固定签名。

## Not yet specified

- **Write 模式**(从选中文本进入,改写/翻译)是否进 v1——听写+上下文读取的廉价衍生,等 01/04 定了再问。
- 系统集成(Calendar / iMessage / Mail / Finder / Music)是否进 v1.x。
- request_screenshot 按需截图优化(04 的 B 路线):v1 全程 flash 每轮带图,用出 token 瓶颈再评估。
- 免提模式 / 唤醒词。
- MCP 工具目录的组织方式(取决于 05 工具协议的结论)。→ 已定 v1 不引 MCP;「MCPToolAdapter 桥接外部 server」留作 v1.x(05 已入雾,此条并入)。
- 会话历史持久化(SQLite?)与回顾 UI。
- 多显示器场景下覆盖窗/截图的细节。
- ASR 中英混合准确率的本机实测(无公开基准,写 ASR 适配器模块时先做一次真人验证)。
- 注入广覆盖实测(浏览器/备忘录/Electron/微信)在 v1 注入器模块开发时做(NemoNoise axHostile 黑名单已有预期)。
- fn 吞键本机 spike(社区证据冲突:「🌐键→无操作」设置后吞键是否可靠;写热键模块时先验证)。

## Out of scope

- **驱动其他 AI 应用**(ChatGPT/Codex/Manus/Grok 四路线)——凭据逆向有法律/伦理风险,私有管道随时被上游破坏,单用户用不上。
- 手机遥控(WebSocket 鼠标)。
- Windows / 跨平台。
- 多用户 / 账号体系 / 遥测 / 服务端组件 / 分发(仅本机构建,不上 App Store)。
