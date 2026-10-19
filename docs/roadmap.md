# VoiceOS 路线图与待办清单

- 更新:2026-10-17(基于 2026-10-16/17 三轮竞品调研 + M1 实施收尾)
- 关联:`.scratch/voiceos-v1/spec.md`(v1 规格)、`docs/adr/0001–0010`(架构决策)、`.scratch/voiceos-v1/impl/`(M1 实施工单)
- 状态图例:✅ 完成 · 🔵 进行/待验收 · ⬜ 未开始

## 1. 当前状态(M1 听写闭环)

- ✅ 代码完工:分支 `feat/m1-dictation`,8 模块 SwiftPM 工程,**157 单测全绿**,工单 I0–I7 全 resolved
- ✅ 真机机器验证:selftest 端到端通过(真实 SpeechAnalyzer 管道出转写,终稿延迟 182ms);菜单栏图标与权限检测经 AX 实证;`.app` 自签打包(`scripts/build-app.sh`),TCC 授权重编译不丢
- 🔵 待用户 HITL 验收:三键触发、三应用混合句子听写、注入正确性(清单已发)
- ⚠️ 已知降级:whisper 终稿 = Stub(实时末值+degraded 标记);SpeechAnalyzerEngine 自持麦克风(AudioIn 空转)
- 修复记录(验证抓出的真 bug):App.init NSApp 崩溃、MenuBarExtra 策略时序(5f38568)

## 2. 模型策略(2026-10-17 定稿)

| 轮次 | 模型 | 备注 |
|---|---|---|
| 纯文本轮 | `glm-5.3` | 1M 上下文 |
| 截图/视觉轮 | `glm-5.3-flash` | **套餐端点内唯一视觉模型** |
| 候选 | `glm-5.3-flashx` | 套餐端点新变体,M2 实测视觉+tool 流式后决定是否替换截图轮 |

- **V 系(4.5V/4.6V/5V-Turbo)不在 GLM coding 端点**(模型表实查:4.5/4.5-air/4.6/4.7/5/5-turbo/5.1/5.2/5.3/5.3-flash/5.3-flashx),要走标准开放平台另付费 → 不进路线
- **Jev(TypeSafe AI,System One 判别式模型,2026-09 发布)**:不做大脑(不生成文本),定位为 **GroundingModel 候选**——Jev 1.14(10-14)加了图像输入 + Box 类型输出,适合"点击落点框选"与门控微决策;号称 200× 快/400× 便宜;early access 独立服务。M4 拿 flash 基线做 A/B,准确率有差再转正。竞品 Liquid AI d1(10-05,带视觉)同赛道备选
- 换模型 = 改 LLMClient 配置字符串(适配器铁律的红利)

## 3. 近期(M1 收尾 + M2)

| # | 事项 | 状态 | 挂靠 | 量级 |
|---|---|---|---|---|
| 1 | 真机 HITL 验收(清单) | 🔵 | — | 用户 10 分钟 |
| 2 | whisper.cpp 真终稿 + 热词(initial_prompt:技术词/人名/仓库名) | ⬜ | Transcriber | 小 |
| 3 | AudioIn 统一供流(一份 PCM 喂实时段+终稿段) | ⬜ | AudioIn | 小 |
| 4 | fn 吞键真机 spike(「🌐键→无操作」后是否可靠) | ⬜ | HotkeyCenter | 小 |
| 5 | Brain 迁移(spike AgentCore:LLMClient 双协议/AgentLoop/ToolRegistry;key 进 Keychain) | ⬜ | Brain | 中 |
| 6 | 上下文包(整屏 ≤1600px JPEG85 + AX 摘要 ≤6K + 选中文本 ≤2K + 环境四件套) | ⬜ | ContextPackager | 中 |
| 7 | 九工具 + InputSynth | ⬜ | ToolCatalog | 中 |
| 8 | 确认门控(规则表:终端 enter/⌘Q;放行+30s 超时;会话内同类放行) | ⬜ | GateKeeper | 小 |
| 9 | TTS 播报 + 热键打断 | ⬜ | Speaker | 小 |
| 10 | 状态浮窗全形态(thinking/executing/speaking) | ⬜ | StatusSurface | 小 |
| 11 | **Edit Mode**:选中文字→说改法→原地重写(Aqua 验证的杀手功能,我们架构近零成本) | ⬜ | Session+注入器 | 小 |
| 12 | **run_script 第十工具**(语音跑 shell/Python,输出回喂;必 confirm) | ⬜ | ToolCatalog | 小 |
| 13 | **听写润色层**(去口癖/标点/列表,per-app 开关) | ⬜ | Brain 复用 | 小 |
| 14 | **注入防护**(上下文包内容标记为数据非指令) | ⬜ | ContextPackager | 小 |
| 15 | **GLM flashx 实测** | ⬜ | 配置 | 极小 |

## 4. 中期(M3 手势 + M4 打磨)

| # | 事项 | 挂靠 | 量级 |
|---|---|---|---|
| 1 | 圈选手势(GestureCore+会话期临时覆盖窗,松键统一拆除) | GestureLayer | 中 |
| 2 | 冻结帧管线产品化(坐标规则已验:不翻 CTM/y_up 换算/scale 实测) | FreezeCapture | 中 |
| 3 | `[img N]` 时间对齐进上下文包 | ContextPackager | 小 |
| 4 | 热帧缓存(1.5s/按住 4s 帧年龄 + NSWorkspace 前台切换失效) | FreezeCapture | 中 |
| 5 | **GroundingModel 适配器(Jev/d1 Box)**:点击落点 A/B(flash 报坐标 vs 判别式框选) | ToolCatalog 旁新协议 | 中 |
| 6 | **判别式门控兜底**(Jev Choice:"这按钮危不危险"秒判) | GateKeeper | 小 |
| 7 | 注入广覆盖矩阵固化 `--selftest`(六应用×五类文本) | selftest | 小 |
| 8 | 30 分钟长会话稳定性回归 | 全局 | 小 |
| 9 | **提示音反馈**(开始/结束听写) | Speaker | 极小 |
| 10 | **每日统计面板**(听写字数/估算省时) | 菜单栏 | 小 |

## 5. 远期(v1.x,按触发再动)

| 事项 | 挂靠 | 量级 |
|---|---|---|
| 技能系统(用户自定义提示词宏+预授权,对齐 AutoClaw 50+ skills) | ToolCatalog 上层 | 中 |
| MCP 桥(外部工具目录) | MCPToolAdapter | 中 |
| 本地 LLM 离线模式(llama.cpp/Ollama;ASR+注入已本地,一键全离线) | LLMClient 配置 | 小 |
| **Shortcuts/AppleScript 桥**(语音触发系统快捷指令,白拿几百个原生动作) | 两个新工具 | 小 |
| 后台子代理(异步调研,语音查进度) | AgentLoop | 中 |
| 定时任务/晨报 | 调度 | 小 |
| 会话历史 SQLite + 回顾 UI | 新模块 | 中 |
| **语音暂存收件箱**(快速捕获不落当前应用) | Session 变体 | 小 |
| **Backtrack/多轮改写**("再短一点") | Edit Mode 扩展 | 小 |
| **剪贴板找回**(撤销刚才粘贴) | TextInjector | 小 |
| 句中语种自动切换(双 locale 择优) | Transcriber | 中 |
| **耳机按压触发听写** | HotkeyCenter | 中 |
| 文件知识图谱 | 新模块 | 大 |
| DOM 浏览器控制(需扩展) | 新通道 | 大 |
| **沙箱预演高危任务**(确认前虚拟屏跑一遍) | GateKeeper+虚拟屏 | 大 |
| **录制→固化脚本**(演示一遍流程→确定性回放) | Gesture+run_script | 大 |

## 6. 明确不做

驱动其他 AI 应用(凭据逆向)· 手机遥控 · Windows/跨平台 · 多用户/账号/遥测/云端 · 全天屏幕记忆(隐私+存储重)· V 系付费模型(套餐外)。

## 7. 竞品参考(2026-10 调研)

**语音+桌面代理(最直接同类)**

| 产品 | 路线 | 借鉴点 |
|---|---|---|
| [Fazm](https://fazm.ai/macos-ai-agent) | AX+DOM+语音 | 文件知识图谱、定时任务、模型 failover、技能同步 |
| [mrmr](https://getmrmr.com/blog/ai-agent-for-mac) | API 集成+语音 | Fn/Fn+Shift 双模式、语音跑脚本、后台子代理、读免确认写必确认、提示注入防护、追问不瞎猜 |
| [Wispr Flow](https://wisprflow.ai/features) | 听写 | 润色层、Backtrack、个人词典、句中语种切换、字数统计 |
| [Aqua Voice](https://aquavoice.com/blog/introducing-edit-mode) | 听写+编辑 | **Edit Mode**、上下文感知落位 |

**computer-use 代理(操作电脑主战场)**

| 产品 | 路线 | 借鉴点 |
|---|---|---|
| [Claude Cowork](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) | **API 优先、屏幕兜底** | 与我们的门控/工具分级同构,验证 ADR 方向 |
| [UI-TARS Desktop](https://github.com/bytedance/ui-tars-desktop)(39.3k★) | 视觉 GUI,可离线 | 离线自足卖点 → 我们的本地 LLM 开关 |
| [Agent S3](https://www.simular.ai/alternatives/computer-use-agents) | 视觉+反思 | **GUI 走不通回落 Python/Bash** = run_script |
| [AutoClaw/AutoGLM](https://www.zhipuai.cn/v1/autoglm) | 桌面+手机 | 技能系统(50+ skills) |
| [OpenAdapt](https://www.turingpost.com/p/computer-use-ai-agents) | 录制→回放 | 演示固化为确定性流程 |
| [CUA(trycua)](https://www.turingpost.com/p/computer-use-ai-agents) | 云沙箱 VM | 高危任务沙箱预演 |

**判别式模型新赛道**

| 模型 | 说明 |
|---|---|
| [Jev](https://typesafe.ai/blog/introducing-system-one-models-and-jev)(TypeSafe AI,2026-09) | System One 判别式,Choice/Score/Box 类型输出,200× 快 400× 便宜;[1.14 加图像+Box](https://www.marktechpost.com/2026/10/14/typesafe-ai-jev-1-14-images-box-long-context) |
| [Liquid AI d1](https://www.marktechpost.com/2026/10/14/typesafe-ai-jev-1-14-images-box-long-context)(2026-10) | 首个对标 Jev 的带视觉判别模型 |

**我们的定位**:语音入口 × 本地优先(ASR/注入已本地,LLM 可切本地)× AX+截图混合操控真机——巨头(纯视觉/云端)与听写工具(无操控)都没占住的缝。
