# 事件总线:入向事实 + AX 并行/键鼠令牌 + 热键统一

2026-10-23(决策票 `.scratch/event-driven-agents/issues/01`(目录已于 ab0dd99 删除,见 git 历史),ZCode CUA 调研 `~/Documents/Learn/macos/computer-use-架构设计-2026-10-19.md` 支撑)。实施状态(2026-10-27 盘点):EventCore(事件/源协议/总线/JSONL 日志)已落地并在组装层实例化,但尚无订阅者、无真实事件源(仅 `VELA_EVENT_DEMO` 示例事件),`SessionCoordinator.runEventAgent` 无调用方;HandToken 未接线。2026-12-13 补记:ADR-0023 已落地——订阅闭包换成路由表 + 节点 + 产出句柄(`EmitHandle`),事件日志换成 SQLite 日志库 `~/.vela/events.sqlite`(经 GRDB);生产路由表里只有任务看板一个业务节点(ADR-0024 第 6 节第 5 步),`runEventAgent` 仍无调用方,HandToken 仍未接线。外部 AI 的 Event Hub 服务端方案(Redis/Kafka/worker 池)被裁掉:多用户平台的病,单进程没有。

## 决策

1. **事件 = 入向事实**:源只报告发生了什么(定时到点/文件变更/热键按下),触发与路由的智能在总线/路由层。加新玩法不动源;事件源协议(`Source`,2026-11-13 由 `EventSource` 改名,避免与 `SourceEvent` 互为倒序)定稿后加源=加适配器,零决策。
2. **并发 = AX 后台主路 + 激活门**(2026-10-23 实现细节讨论修订,原「键鼠令牌为中心」定位作废):AX 定向动作(AXPress/AXSetValue,后台窗口)是主路——不抢焦点、真并行、无锁;无人值守批次默认开**激活门**(原生拒绝全局 CGEvent,结构性禁止抢前台)。event 路径(全局键鼠)的稀缺资源是**前台焦点**而非事件流:语音会话特权使用;无人值守遇 event-only 操作(拖拽/画布/AX 缺失)不排队、走三级制(推迟到空闲/锁屏或挂起等人,ADR-0017)。手令牌降为手模块内的并发保险丝,不再是架构概念。
3. **事件落盘 JSONL 可回放**(2026-12-12 被 ADR-0023 第 10 节修订:事件日志换成 SQLite 日志库 `~/.vela/events.sqlite`,经 GRDB 访问;不轮转、先全留,启动不再全量读回;旧的 `events.jsonl` 不迁移、不读也不删):与 Conversation 落盘同路数;查询/SQLite 等真实需求出现再迁。
4. **统一发生在会话层,不在事件层**(2026-10-23 实现细节讨论修订,原「热键统一进总线+SessionCoordinator 退位」作废;2026-11-15 ADR-0023 提议、2026-12-10 拍板再修订,随 ADR-0024 第 6 节第 6 步落地:热键仍不经总线,但语音识别完的一句话与打字提交的一句话作为事件进总线,见该 ADR):热键是会话**控制信号**(按下-松开配对、点按=打断、抢占麦克风,硬实时),不是入向**事实**——消费者是会话协调器而非 agent,故不经总线。热键中心→会话协调→开麦路径一行不改(「按下即开麦不回归」由不动它保证);事件总线只承载能唤醒 agent 的信号。两种入口(热键/事件)在会话协调器汇合,语音永远最高优先级。热键动作旁记进事件日志(观测统一),控制流不经 hub。
4b. **EventHub 准入标准:能直接唤醒 agent 的入向事实才进**(用户 2026-10-23 拍板)。信号到达应当导致一个 agent 会话开始,才配成为事件;条件型状态(屏幕解锁=触发补跑、前台切换=门控要读)不进总线,归会话层/工具层。EventHub 是 agent 的闹钟,不是系统的日记。连带修正:无人认领的事件**只记录不唤醒**(不再落给通用助手兜底——否则宽订阅源下每条事实都吵醒通用助手,准入标准被架空)。
4c. **EventCore 是独立模块,入口/出口各一个统一类型**(用户 2026-11-13 拍板;「只依赖 Foundation」2026-12-12 被 ADR-0023 第 10 节修订:还依赖 GRDB,`standaloneImports` 放行 Foundation 与 GRDB,仍不 import 任何其他内部模块):只依赖 Foundation,不 import 任何其他模块(`EventCoreTests.standaloneImports` 守着)。
   - **入口 `SourceEvent`**:来源只能填它能说的——`id`(来源给的稳定编号,同一件事无论报几次都相同)、`type`、`subject`(说的是哪个对象,归并事项用)、`summary`(一句话给人看)、`body`(EventCore 自带的 `JSON`,不可信资料)、`link`、`occurredAt`。
   - **出口 `SubscriberEvent`**(2026-12-10 被 ADR-0023 第 5、6 条修订:深度只记录、不设上限,`maxHops` 与「超过只记录不派发」已删;`causedBy` 换成 hub 每次投递交给节点的产出句柄 `EmitHandle`,深度由 hub 按投递推算;盖章字段另加根事件序号 `rootSeq`):来源字段原样保留,加 hub 盖的章——`source`(attach 时绑定,事件自报不了)、`seq`(单调序号)、`recordedAt`(hub 收到的时刻)、`hops`(事件链深度,外部事实为 0,处理事件时再发的 = 触发者 + 1,超过 `EventHub.maxHops`=8 只记录不派发)。盖章字段不在入口类型里,来源经 `attach` 交的事件结构上填不了;这是进程内的约束而非安全边界(出口类型可解码,直接调 `receive(_:from:)` 可自报来源),链深按父事件 `max(0, hops) + 1` 计,`causedBy` 由组装层在 agent 发事件时传。命名照 Kafka `ProducerRecord`/`ConsumerRecord`:同一名词 + 使用方角色。
   - **幂等**(2026-12-12 被 ADR-0023 第 10 节修订:去重靠日志库里(来源, 编号)的唯一索引、序号取库里最大的,启动不再读回;日志不轮转,去重记录不再淘汰。没落盘就不派发不变,写盘失败不再静默):按 (来源, id) 去重,去重集与序号在 hub 启动时从事件日志恢复,重启后照样只处理一次;没能写进日志的事件(如 body 含 NaN、写盘失败)不派发、不占序号,来源可重发。日志轮转只留一档旧档,更早的去重记录随之淘汰。
   - 原 `conversationID` 删除:会话应挂在事项(`subject`)上,不由事件指定。需要交给 agent 时由组装层转换,EventCore 不知道 agent 的存在。
5. **输入收口单点「手」(HandsKit)**:全部输入合成与 AX 动作经一个模块(令牌/双路径/激活门/帧验证/actionSent);后台 v1 只 click/type/set_value,拖拽必须前台(公开 AX 无拖拽动作)。

## Consequences

- SessionCoordinator 的「等收尾/不抢转写器」逻辑迁入会话工厂,退位即删。(已作废:2026-10-23 第 4 条修订后 SessionCoordinator 不退位,本条是残留,见 ADR-0023 Consequences。)
- 多会话并行下,共享资源(转写器/通知)由会话工厂仲裁,EventHub 不掺和。
- 拆签名 Helper 进程(ZCode 铁律 1 的完全体)暂不做:TCC 已落主 app,进程内单点先行;若未来 TCC 归因/隔离出问题,拆分条件=「多入口输入出事故且进程内无法约束」。
