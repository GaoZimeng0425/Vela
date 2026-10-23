# Wayfinder Map: 事件驱动的多 Agent Vela

> 铺图会话 2026-10-23。来源:用户提出「事件驱动 agent 系统 + 不同 agent 配不同工具/skill/MCP」,附外部 AI 的 Event Hub 架构建议(多渠道服务端平台形态)。

## Destination

一份可 `/implement-spec` 的规格(`.scratch/event-driven-agents/spec.md` + 配套 ADR):Vela 从「热键驱动的语音助手」长成**事件驱动的个人 agent 宿主**——统一事件总线(Event Hub 的单机形态)、可自由插拔的事件源、AgentProfile 多 agent 分工(工具/skill/MCP 各自配给)、回复反向适配。纯本机单进程,复用现有地基(AgentCore/适配器铁律/门控/延续链)。

## Notes

- 域:单用户单进程 macOS app;适配器铁律(能力边界一律走协议);ADR-0011 判定 AgentCore 骨架健康——本轮是**扩展不是重写**。
- **外部建议的裁剪立场**(铺图会话定):Event Hub 思想内核采纳(统一事件协议/入向适配器/路由/回复反向适配);服务端组件(Redis/Kafka/NATS、worker 池、Webhook 治理、多用户)一律不进。
- **用户拍板**(2026-10-23):①长在 Vela 里(非独立平台/非轻服务端);②首批 agent 三类:按事务分工的本机 agent、无人值守自动化 agent、MCP 增强型 agent;③**事件中心做成可自由扩展的地基**——事件源=即插即拔适配器,「我想要什么事件就有事件」,铺图不预设源清单;④MCP 先调研生态不预设 server。
- 技能:决策票 grilling + domain-modeling;调研票 research;手感问题 prototype。
- 背景:原版 VoiceOS 逆向报告 `docs/research/voiceos-analysis.md`;OpenClaw/Peekaboo 调研(本机 agent 宿主形态参照)在用户记忆/调研文档中。

## Decisions so far

- **实现细节讨论修订(2026-10-23,图收工后,两轮)**:第一轮——①热键不经总线(会话控制信号非事件;统一发生在会话层,热键路径不动);②EventHub 准入=能直接唤醒 agent 的入向事实(条件型状态不进);③无人认领=只记录不唤醒;④AX 后台为主路+激活门主力(用户 ZCode CUA 调研对齐),键鼠令牌降级保险丝,event-only 走三级制不抢前台。第二轮(grill 三问)——⑤后台观察=模型主动拉(list_windows+按窗口树);⑥ref 生命周期=AX 引用直持(单进程红利,帧契约全套不搬);⑦MCP 进程治理三件套照单全收(退避重启/stderr 入日志/SIGTERM 宽限+僵尸回收)。ADR-0015/spec 已全部更新。
- [写规格收口](issues/06-write-spec.md):spec.md(9 节+M1–M6)+ ADR 0015–0018 + CONTEXT.md 九词条落盘;图收工,下一步 /implement-spec 从 M1(事件地基)开工。

- [AgentProfile 多 agent 定义](issues/02-agent-profile.md):预置内建+用户 JSON(~/Library/Application Support/Vela/Agents/);首批三预置=通用助手/电脑操控专精/无人值守巡检;skill=markdown 指令文档注入 prompt(可执行交给 run_script,多 agent 共用);路由=声明式订阅(source/type 匹配)+通用助手兜底。
- [MCP 生态调研](issues/03-mcp-ecosystem-research.md):官方 swift-sdk 0.12.1 唯一成熟选项但不 spawn 子进程(Process 生命周期=最大自建工程);桥接=mcp:<server>/<tool> 前缀纯装饰器、GatedExecutor 零改动;inputSchema→ToolParam 投影策略留写规格票;server 自报注解不可信只能当降档信号;fetch=Python/uvx、github 参考版已归档(现行 Go 官方)。文档 research/03-mcp-ecosystem.md。
- [无人值守生命周期](issues/04-unattended-lifecycle.md):事件起会话做完即散(复用延续链);静默成功/失败必报(按 replyChannel 可覆盖);任务执行期防睡保跑(IOPMAssertion RAII,绝不常驻)+锁屏读照跑/动作推迟解锁补跑(只补最新一次);失败不重试、通知即死信(动作非幂等)。
- [安全与放行](issues/05-safety-and-gating.md):无人值守动作三级=直通白名单/高危绝对禁(配置也不给开,不执行而非不弹)/灰区挂起等人(超时 30min 自动取消按失败报);MCP 工具默认需放行+链记忆(挂载=可用≠信任,注解只降档);每 agent 独立放行链与延续链;事件 fact 包数据边界防注入(│ 前缀协议+prompt 条款推广)。
- [统一事件协议与总线](issues/01-event-schema-and-bus.md):事件=入向事实(源纯报告,智能在路由);并发=AX 并行+键鼠令牌(语音最高优先级,lease/activation gate/双路径照 ZCode CUA 调研);事件落盘 JSONL 可回放;热键直接统一进总线(SessionCoordinator 退位);「手」模块收口全部输入合成,后台 v1 只 click/type/set_value(拖拽必须前台)。

## Not yet specified

- 具体事件源(定时/文件变更/通知/日历/…)的实现序与各自权限路数——事件源协议已定稿(01),现在是廉价适配器,按用户实际需要逐个毕业成票,不预切。
- agent 管理 UI(设置里加 agent 页?现在用 JSON 文件,UI 等手感沉淀后再毕业)。
- Vela 反向作 MCP server(调研估可行,本轮不做)。
- skill 的目录化演进(商店/共享/版本,等真实使用量说话)。
- 事件观测面板 UI(M6 只做回放读侧,界面等真被需要)。

## Out of scope

- 远程 IM 渠道(Telegram/X/Discord/Webhook)与任何常驻服务端组件——destination 重画时作为新 effort 再来。
- 外部消息中间件(Redis/Kafka/NATS)、worker 池、多用户/多租户。
- 重写 AgentCore 骨架(ADR-0011 健康判定;本轮只做扩展)。
