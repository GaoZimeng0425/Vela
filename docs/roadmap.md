# Vela 路线图

- 更新:2026-10-27(全局梳理会话:代码 / ADR / 提交历史三路盘点 + 用户两轮拍板)
- 关联:架构决策 `docs/adr/0001–0019`;领域词汇 `CONTEXT.md`;调研 `docs/research/`
- 里程碑命名:分两条线,编号不再混用——**语音线 M1**(听写闭环)、**语音线 M2**(Agent 与 AgentCore);**事件线 E1**(事件地基)。提交历史里的「M1 事件地基」(f14085a,合并 6f7fa55)即事件线 E1。
- 状态图例:✅ 完成 · 🔵 进行 · ⬜ 未开始 · ⏸ 暂缓

## 1. 当前状态(2026-10-27 盘点,只列事实)

**能用**(组装层装的是真实现、真实路径跑得通)

| 功能 | 现状 |
|---|---|
| 听写 | 按住说话,实时上屏,注入三级回落(ADR-0007);终稿 = 系统定稿直通,带字级时间片段(ADR-0005 修订、ADR-0019 P0);whisper 重解码位空着 |
| Agent 会话 | 每轮 AX ref 观察;8 个工具(open_app / type_text / press_key / click / scroll / run_shortcut / run_script / look,look 仅多模态开时);每次最多 5 步 |
| 确认门控 | 4 条规则:终端回车或带换行文字、⌘Q、run_shortcut、run_script 逐条;放行 30s 超时 |
| 改写选中文字 | 有选区先试原地改写,不是改写指令转交 Agent |
| 会话延续 | 30 分钟窗内接上一场(≤60 条),放行记忆随链(ADR-0014) |
| 播报与提示音 | 结果语音播报;开始/成功/失败提示音 |
| 设置与菜单 | 三个热键自录(无默认)、按住阈值、模型(默认 glm-5.3-flash,改后重启生效)、多模态开关、权限页;菜单栏快捷指令列表 |
| 用量记录 | 按天记会话数与字数(JSON);菜单栏显示「今日 N 次 · N 字(累计…省约 N 分钟)」 |

**有代码、未接线**:事件总线(路由表与 SQLite 日志库已落地,生产路由表只接了任务看板一个节点;无真实事件源,只有 `VELA_EVENT_DEMO` 示例事件;`runEventAgent` 无调用方);HandToken;指点(只在调试注入下可用:`VELA_AGENT_DEMO=1` 配 `VELA_AGENT_POINTS`)。

**只有 ADR、没有代码**:AgentProfile(ADR-0016)、无人值守三级制(ADR-0017)、MCP 桥(ADR-0018)。

**已知质量缺口**:中英混合识别字错率高(通用模块 32.6%、听写模块 41.1%,6be28a3;识别线暂缓待用户体感,9915077);决策约 5s/步(ADR-0011);预热冷/热启动实测待用户验收(188227b)。

## 2. 主线(2026-10-27 用户拍板):当面语音操控做到日常可用

事件驱动线停在 E1 骨架,三份已立项 ADR(0016/0017/0018)暂不实施。主线内顺序:

| # | 事项 | 状态 | 依据 | 量级 |
|---|---|---|---|---|
| 1 | 指点 P0:终稿带字级时间 | ✅ da2d93f | ADR-0019 | 小 |
| 2 | 指点 P1:hit-test → ref 钉住 → 「用户指了」→ 观察去坐标 | ✅ 982c89b | ADR-0019 | 中 |
| 3 | 指点 P2:覆盖窗 + 工具栏(每次 Agent 会话浮出,状态浮窗旁)+ 会话期工具键 + 图钉 / 圈选 | ⬜ 下一项 | ADR-0019 定案节 | 中 |
| 4 | 指点 P3:截图工具 | ⬜ | ADR-0019 | 小 |
| 5 | 指点验收 ②–⑦(工具键手感、松键归零、Electron 命中率、空闲不抢键、去坐标后仍会 look、慢 app 不拖收口) | ⬜ | ADR-0019 验收 | 小 |
| 6 | 中英混合识别(换识别内核或接重解码终稿;真人语料复核) | ⏸ → 主线第二段 | ADR-0005、6be28a3 | 中 |
| 7 | 决策延迟(更快文本模型、首步规则直达) | ⬜ 主线第三段 | ADR-0011 | 中 |

指点的后续(不在 v1):录音起点时间锚点 → 子句级对齐;箭头与智能圈选;工具栏自动隐藏;多显示器摆放;免提长会话里的工具栏生命周期。

## 3. 暂停的事件驱动线

| 事项 | 状态 | 依据 |
|---|---|---|
| E1 事件地基(事件/源协议/总线/JSONL 日志) | ✅ 6f7fa55(合并 f14085a;未接订阅) | ADR-0015 |
| 第一条真实事件源 → 唤醒 Agent(定时或文件变更) | ⬜ | ADR-0015 |
| AgentProfile(预置 + 用户 JSON、skill、声明式订阅) | ⬜ 已立项 | ADR-0016 |
| 无人值守三级制 + 激活门 | ⬜ 已立项 | ADR-0015 / 0017 |
| MCP 桥 | ⬜ 已立项 | ADR-0018 |

## 4. 候选(未立项,按触发再动)

| 事项 | 备注 |
|---|---|
| 听写润色层(去口癖 / 标点 / 列表,按应用开关) | 原近期 #13,未做 |
| GroundingModel 适配器(Jev / d1 框选) | 指点认不出元素时的点击落点;与 look 对照 A/B |
| 判别式门控兜底 | 「这按钮危不危险」秒判 |
| 注入广覆盖矩阵固化进 `--selftest` | 六应用 × 五类文本 |
| 30 分钟长会话稳定性回归 | |
| 独立统计面板 | 菜单栏已有当日 / 累计摘要 |
| 本地 LLM 离线模式 | ASR 与注入已本地 |
| AppleScript 桥 | 快捷指令桥已有(run_shortcut) |
| `run_script` 的 Seatbelt 沙箱 | 2026-12-14 拍板留二期(ADR-0025 第 6 节):`/usr/bin/sandbox-exec` 包子进程,限写目录、封 `~/.ssh` `~/.vela`、默认断网;落地后「只读规划」可放开只读命令、「始终允许」清单也不再能被同用户进程伪造 |
| 后台子代理 · 会话历史与回顾 UI · 语音暂存收件箱 · Backtrack 多轮改写 · 剪贴板找回 · 句中语种切换 · 耳机按压触发 · 文件知识图谱 · DOM 浏览器控制 · 沙箱预演高危任务 · 录制→固化脚本 | 原远期清单,未动 |

## 5. 已被取代的旧计划(留档,勿再按此推进)

- 圈选手势 / 涂鸦 / 冻结帧管线产品化 / `[img N]` 时间对齐 / 热帧缓存 → 被 ADR-0019 指点(符号路线 + 显式工具)取代。
- 每轮带图的上下文包 → ADR-0011 改为 AX ref 观察 + look 按需。
- fn 吞键 spike、CGEventTap 热键层 → ADR-0012 用户录制热键取代。
- 九工具 + risk 字段 → ADR-0011 收敛为 7 + look、门控改执行器中间件。
- whisper 终稿 → ADR-0005 修订,第一版终稿直通系统定稿。
- 技能系统 / MCP 桥 / 定时任务 → 已分别由 ADR-0016 / 0018 / 0015 立项,见第 3 节。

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
