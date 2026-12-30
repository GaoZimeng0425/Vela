# 定时的事做完后推给手机:加一条推送流,手机弹系统通知

2026-12-30 立。起因是用户同日问「Vela 的定时任务会推送给手机吗? 手机会有系统提醒吗」,答「都不会」,他定:「手机要有系统通知, mac 暂时不用」。

## 背景

定时到点发 `schedule.<名>`,默认路由给主 Agent(ADR-0024、ADR-0046),主 Agent 读任务说明开一轮:自己做,或者派给干活 Agent、结果回来再开一轮。这一串做完只在对话窗口的消息列表里多一轮;手机端只有放行通知(ADR-0036),对话流在 App 退到后台时就关了,做完这件事没有任何一路送到手机上。手机需求文档(`docs/research/mobile-prd.md`)把「提醒」「做完了」两类通知排在第二批,还没做;它还写明「做完了」打算用任务流做——但主 Agent 自己做完的那一轮在看板上没有卡,任务流覆盖不到。

## 动手前定的八条

1. **只做手机**。Mac 上不加任何系统通知(用户定);定时那一轮在 Mac 上照旧只进对话窗口。
2. **推什么:定时开的那一串事情全部做完**。主 Agent 一轮收尾时三条都成立才推:
   - 这一轮读进账的输入里,有根子是定时事件的。「根子」= 事件日志里每条事件的 `rootSeq`(ADR-0023):定时事件自己是根;它开的那一轮里派出去的任务,完成后回来的 `task.completed` 根仍是那条定时事件。所以只看来源标签不够(结果回来那一轮标的是「任务结果」),要看根。
   - 这一轮里没有人插话(开头的输入与轮中插队的都不是人说的话)。人插了话,回复是回给人的,不是「定时的事做完了」。
   - 这条链上没有还在跑的任务。只派了活的那一轮不推,结果回来、活都结束了的那一轮才推:不然「每周五写周报」会先推一条「已派活」,再推一条结果。
3. **怎么收的尾决定写什么**。正常收尾:标题「定时「X」做完了」,正文是最终回复的开头。出错、到步数上限、原地打转、输出被截断、放行被拒或等放行超时:标题「定时「X」没做成」,正文是 Mac 给的那一句原因。被用户停掉的不推(人就在停它)。X 是定时项的标题(配置里的 title,没配是名字),补发的带着「(补发)」。
4. **通道:契约加一条推送流** `PushService.Watch`(`proto/vela/remote/v1/pushes.proto`)。首条是最近 10 分钟内的推送(整份,按先后),之后是新推的;流不以 OK 收尾,停机与断开都是 `UNAVAILABLE`(stream_cancelled),Mac 太旧是 `UNIMPLEMENTED`。契约修订号 2 → 3。旧手机连新 Mac 照常(它不开放行流以外的流);新手机连旧 Mac 得 `UNIMPLEMENTED`,不重开、不报错。不动对话流、任务流、放行流。
5. **Mac 留 10 分钟**。没手机连着时推送照样记着,手机 10 分钟内连上来就补拿;超过 10 分钟的不补(那是历史,打开 App 就看得到)。最多留 64 条,超的即使还在 10 分钟内也翻掉最旧的。
6. **手机:常驻服务在它自己那条连接上多挂一条推送流**。后台基础设施(前台服务、连接、常驻通知)不动。App 在后台才弹;回到前台把已弹的撤掉(与放行通知同一条规矩:内容已经在眼前)。同一条推送送到两次(重连补拿)只弹一次:按 `push_id` 认,系统通知的号也取自 `push_id`,重发是静默替换。没有通知权限就只是不弹,服务照常跑。
7. **通知的样子**:渠道「做完了」,普通级别(响一声,不悬在顶上);点开进对话页、滚到那一轮(通知带那一轮首行的行号;手机手里没有这一行就只进对话页)。标题与正文由 Mac 写好下发(显示名由 Mac 下发,ADR-0036 实施记录第 1 条),手机不拼。
8. **判定放在 Mac**。手机不自己从对话流里猜「哪一轮做完了」:对话流在后台不开,而且它看不到事件的根。

## 对照

**DSH 怎么做**(本机 `~/Learn/agents/coding-agents/deepseek-harness`,2026-12-30 读源码):

- 定时到点:`drive()`(`packages/schedule/schedule/src/runtime.ts:240-265`)→ `deliverDue()`(273-325)→ `send()`(392-407)往会话里投一条 `source: { kind: 'schedule' }` 的消息,`agent.followup(message)` 开目标 Agent 的轮;开完只有 `watchExecution`:`agent.whenIdle()` 之后 `changed()` + `requestDrive()`,只影响调度自己,没有「送给人」的出口。Vela 的定时到点同样是开一轮,这一步一样。
- 一轮结束怎么告诉外面:会话事件 `'turn/end'` 带 `TurnEndReason`(`packages/core/session/src/types.ts:290,299,202-231`);后台作业的结算 `CompletionDelivery = 'quiet' | 'wakeup'`(`packages/jobs/tool-jobs/src/index.ts:36`),`deliverSettlement`(359-400)空闲时开一轮、忙时注进下一步——都只写会话。
- 壳层的提醒:`SessionStatusService`(`packages/client/ui-session-status/src/index.ts:47-50,125-129`)任何一轮结束(做完、失败、取消)都记一条未读,不分是不是用户发起的;客户端 `status.ts:184-196,211-213`:这一场的**主视图可见且有焦点**时暂不显示未读,`acknowledge.ts:37-53` 可见时自动确认。桌面端唯一的系统通知是强制更新(`apps/desktop/src/update-attention.ts:42-55`),没有把未读接到系统通知的桥(README 第 100 行自己写成以后的「notification work」)。
- 没有「通知用户」的工具(`ask_user_question` 是问人,`present` 是交付物,`send_message` 是发给别的 agent);没有手机端的任何设计,出站的远程通道只有实验性的 IM(Telegram 等)。
- **因果根它没有**:消息只有 `source.kind`,`turn/start`、`turn/end` 没有 parent 或 root;发起者(`initiator`)是进程内的 `AsyncLocalStorage`,定时投递还特意用 `withoutInitiator` 剥掉。所以「定时那一串全部做完」在它那里判不出来,只能拼。

**照搬的**:

- 「人正看着就不提醒」:DSH 的客户端在主视图可见且有焦点时不显示未读;Vela 的手机 App 在前台时不弹通知(放行通知本来就是这个规矩,推送沿用)。
- 「一轮结束算一条要人看的」这个概念,但收窄到定时链。

**有意不同的**:

- DSH 任何一轮结束都算未读,Vela 只推定时链:手机需求文档的「安静」原则——会响的只有等你点头、提醒、任务有结果三样;用户亲自起的活,人多半就在那台设备前。PRD 的「做完了」整类(人起的任务做完也通知)留给第二批。
- Vela 等整串做完再推,DSH 没有这个概念;靠的是 `rootSeq`(ADR-0023 第 7 节,`EventHub.record` 里 `rootSeq: parent?.rootSeq`,`Sources/EventCore/EventHub.swift:148`)。按根查这条链上的任务事件(`EventStore.events(rootSeq:)`,`Sources/EventCore/EventStore.swift:328`),再问看板每件结束没有。
- 通道:DSH 没有可搬的,用 Vela 自己的远程服务(ADR-0036)。

**系统自带或别家的更简单做法**:

- Android 的云推送(FCM):要经过 Google 的服务器,ADR-0036 第 1 节第 10 条与手机需求文档第 13 节都不走云端。不选。
- 第三方通知服务(ntfy、Pushover 这类,经 Webhook 发):把对话内容发给别家,还多一个要守的秘密;不选。
- 手机后台开对话流自己判:比一条几十字节的推送流重得多(草稿、工具行全都来),而且对话流里看不到事件的根,「结果回来那一轮也是定时链」判不出来。不选。
- 用任务流:主 Agent 自己做完的那一轮没有卡,得给主 Agent 的每一轮造假卡。不选。

**DSH 没有的**:手机推送本身。

## 代价

- 多一条常开的流(每台手机在后台时四条:放行、任务进度、推送,前台另加对话)。推送流只在有推送时才有消息,空闲时没有流量。
- 契约修订号变了:两端要一起更新才有推送,只更新一端没有(也不坏)。
- 「链上没有在跑的任务」是按根查事件日志判的:任务事件不带根的路径(用户手改路由表造成的旁路)会让判定漏掉一件在跑的任务,那时会早推一条。

## 没做的与已知限制

- 铃声开关、免打扰时段、不响的渠道:手机需求文档第二批的事;这一版只建响的那一个渠道。夜里定的定时也会响。
- Webhook、插件开的那一轮不推;用户亲自起的任务做完不推;错过的定时(超过 6 小时作罢)不推。
- 路由表里把定时直通给干活 Agent 的(不经过主 Agent):那一轮主 Agent 不经手,不推;活做完回到主 Agent 的那一轮照推。
- 手机断线超过 10 分钟的不补;Mac 睡着时定时不响(ADR-0017),也就没有推送。
- 锁屏休眠(Doze)下系统可能掐断常驻服务的连接,推送与放行通知有同一个风险(手机需求文档第 14 节「锁屏时系统杀后台有多狠」),要实测。
- 多台手机配对着的话都收到。
- 重启接回的输入走 `MainAgentRunner.fallbackInput`,没有根:重启前定时开的那一串,重启后收尾的那一轮不推。
- 真机上的样子没核过(这台机器上看不了手机屏),见实施记录。

## 起过的名字(待用户过目)

领域词——**推送**:Mac 主动发给手机、让手机弹系统通知的一条(不走云端);现在只有一种,定时的事做完了。代码里的——契约 `PushService`(`Watch`)、`Push`、`PushEvent`、`PushSnapshot`、`WatchPushesRequest`、`PUSH_KIND_SCHEDULE_DONE` / `PUSH_KIND_SCHEDULE_FAILED`;Mac `RemotePushService`、`RemotePushSource`、`PhonePushSource`(适配器)、`SchedulePushCoordinator`(判「定时那一串做完了」)、`MainTurnEnd`(运行器报一轮收尾的那份)、`InputRoot`(输入的根:事件的类型与序号)、运行器上的 `onTurnEnded`;Android `PushStream`、`PushWatch`、`PushNotifier`、`AndroidPushNotifier`、`FakePushMac`(测试)、对话页的 `locateRowId`;界面上的——渠道「做完了」、通知标题「定时「X」做完了」/「定时「X」没做成」。

## 实施记录

2026-12-30 立即做完(功能提交 `395b4889`、`483d615c`,分支 `feature/phone-push`;决策记录原编 0059,与另一会话同日的「消息动作」撞号,按先提交的留着、后提交的改号,同日改到 0061,提交 `a6e4e6ae`)。全部由 ZCode 在一个会话里做:三路只读调研子代理(DSH 的做法、Mac 端现有接法、Android 端现有接法),方案、两端代码与测试由主会话写,评审交独立的只读子代理。

- **测试**:Mac 端新增 RemotePushServiceTests 3 条、SchedulePushCoordinatorTests 6 条、PhonePushSourceTests 3 条、PushFlowFixtureTests 1 条(录制后比对模式重跑一致),MainAgentRunnerLifecycleTests 加 2 条、MainAgentNodeTests 加 1 条;连同改动牵连到的几组一起跑过。Android 端新增 PushStreamTest 3 条、PushWatchTest 4 条、PushNotificationTest 3 条、PushFixtureTest 1 条(读 Mac 录的同一份样例),ApprovalWatchTest 加 1 条、AppViewModelTest 加 1 条;与这两类原有的一起 49 条全过。
- **变异验证没做**(合并前赶两小时线);评审按代码推了一遍哪些新测试在实现改坏时会红:去快照、改次序、停机不错收尾、不清订阅、窗口与上限、三条判定、按根查在跑的任务、正文截取、首行行号、`MainTurnEnd` 的字段与时机、根的计算、重开与 Mac 太旧、去重与前台不弹、通知替换、点通知回对话页——各有对应的测试。
- **评审**(一轮,只读;结论「通过」,没有必须修)留下七条建议,合并后再说:
  1. `SchedulePushCoordinatorTests` 里判「不推」靠等 50 毫秒:换成「查询已经发生过」的正信号(让查事件的闭包计一次数,等到它被叫过再断言为空),可以去掉这段等待。实现正确时不会偶发红,只是坏实现可能漏检。
  2. `SchedulePushCoordinator.turnRowID(in:)` 取「列表里最后一条事件标签」:开轮时一次读进两条事件的(定时与之前排队的另一条),取到的是后一条的行号。按本轮开头的输入找那一行更准;不改也不坏——手机找不到那一行就只进对话页。
  3. `PushStream` 的 `MutableSharedFlow` 没有回放:听的一方不在场、或缓冲满 64 条时会静默丢。现在的接线到不了(听的一方在开流前就 collect),加一行注释说明这个前提,或换成 Channel。
  4. 组装根里「按根查事件」把读库失败折算成空链:那一轮可能早推一条「做完了」。让闭包失败时回 nil、协调器跳过这一轮就堵上了。
  5. 15 秒内对同一轮再点一次通知,对话页不会重新滚(`locate` 的值没变,效果不重跑);影响很小。
  6. `PushStreamTest` 判「Mac 太旧不重开」靠固定 300 毫秒;想更硬就给假 Mac 加「重开时落标记」再等一个正信号。
  7. `ApprovalWatchTest` 判「重连补来不重弹」靠固定 200 毫秒,同上。
- **评审补出的一条限制**已加进上面「没做的」:重启接回的输入没有根,重启后收尾的那一轮不推。
- **没验的**:真机上一项没验——通知的样子与声音、点开滚到那一轮、锁屏休眠下连接断不断、Mac 太旧时的沉默。由用户按汇报里的步骤上机看。
