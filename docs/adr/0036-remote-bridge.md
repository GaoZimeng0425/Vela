# 手机遥控:RemoteBridge 与 Vela 的 Android 端

2026-12-19。用户让看看 herdr-chat-bridge(本机 `~/Documents/Learn/macos/herdr-chat-bridge`,用手机聊天界面遥控 Herdr 里跑的 Claude Code:Mac 菜单栏 app 内嵌 gRPC 服务端,Android 客户端)能不能搬过来,让 Android 手机连上 Vela;顺带问仓库要不要改成 monorepo。路线图第 6 节原把「手机遥控」列为明确不做。看过两边的盘点后,用户 2026-12-19 拍板解禁,选了「搬通用层、Vela 的契约自己重写」,同日把输入归类、离屏执行、第一版范围、仓库布局、名字、视觉、配对入口、默认监听、后台提醒逐项定下(第 1 节)。第 3 节之后是按这些定下的做法,实施时可按评审调整,改了在本文追记。

herdr-chat-bridge 下文简称 herdr,路径相对它的仓库根;Vela 的路径相对本仓库根。

## 1. 决策(用户拍板,2026-12-19)

1. **解禁手机遥控,走「搬通用层、契约重写」**。没选「把 Vela 当成 herdr 里的又一种 Agent」(herdr 的整套模型以 Herdr 终端为键,Vela 不是终端,两个产品会耦在一起)和「维持不做」。路线图第 6 节删去这一项。
2. **同仓,新增两个目录**:根目录的 `Package.swift`、`Sources/`、`Tests/` 不动,新增 `android/`(客户端)与 `proto/`(两端共用的契约)。proto 与两端代码同一个提交改。没选「全面重排成 herdr 那样的子目录布局」(Vela 只有一个 Swift 包,重排只换来路径大迁移)和「Android 单独一个仓库」(契约要跨仓同步)。
3. **手机上发的话算当面打字**:和对话窗口打字走同一条路进主 Agent 的插队格,受权限档管,能直接让 Agent 派活动手;来源标签记「手机」。没选「算资料(同 Webhook)」。
4. **人不在 Mac 前也照常执行,放行卡推到手机**:不加新门控,要放行的照现有规则(ADR-0008、ADR-0025)在手机上点。代价:执行时 Mac 前台会被切走,可能动到用户留在屏幕上的东西。没选「先做无人值守三级制(ADR-0017)再开放」和「手机来的任务只许不碰前台」(那是按来源另裁一套工具,等于新门控)。
5. **第一版全量对齐对话窗口**:消息列表、发送与停止、放行卡、任务卡与看板、命令(范围见第 4 节)。
6. **名字**:Mac 端新模块 `RemoteBridge`(与 `ShortcutsBridge` 同一种「X + Bridge」构词);决策记录 `0036-remote-bridge`(用户定时说的是 0035,同日 0035 已被「入口的设置界面」占用,顺延,名字不变);Android 应用桌面上叫「Vela」,包名 `com.gaozimeng.vela.android`。
7. **Android 视觉照 Vela 的 `DESIGN.md`**:颜色、字号、圆角从同一份令牌生成 Compose 的主题;先给 `DESIGN.md` 补手机端的说明(ADR-0027:要加新档先改它)。没选「沿用 herdr 安卓的样子」。
8. **配对入口在设置窗口新加的一页「手机」**:二维码、在听的地址、连着的手机、换令牌都在这页,菜单栏不加东西。
9. **默认不监听**:「手机」页打开才在网络上监听,开关记在设置里、重启照旧。
10. **后台提醒用常驻通知保持连接**:App 不在前台时由前台服务挂一条轻量连接,来放行卡弹系统通知、点开直达;不走任何云推送(路线图第 6 节「云端」仍不做)。代价:通知栏常驻一条、多一点耗电,有的 ROM 会杀后台。
11. **只做 Android**,iOS 不做(同 herdr 2026-11-28「只做 Android」的取舍)。

## 2. 现状(本次核实的)

### 2.1 herdr 里能搬什么

- Swift 服务端 `HerdrBridgeKit/Sources/HerdrBridgeKit/` 共 14273 行。通用、可直接搬的约 1200 行:gRPC 服务端骨架 `BridgeServer.swift`、每次调用验令牌并按来源网段准入的拦截器 `AuthServerInterceptor.swift`、准入 `Admission.swift` `NetPolicy.swift` `Whois.swift`、多网络同时监听与地址变化重听 `ListenPlan.swift` `LocalAddresses.swift` `Relisten.swift` `Coalescer.swift` `NetworkAddressWatcher.swift`、令牌 `TokenStore.swift`、二维码 `QrCode.swift`、可取消的流转发(`AgentSource.swift` 前 100 行),以及配对码 `HerdrBridgeKit/Sources/HerdrPairing/PairPayload.swift`。思路可借鉴要改写的约 2700 行:打开流先发整串、之后发追加与改一条(`ProjectedFeed.swift` `Projection.swift` `ChatService.swift` `ChatSource.swift`),列表监视先发快照再推增量(`AgentsService.swift`),确认卡挂起表(`PendingApprovals.swift`,先答者生效,四种结束),等。其余约 1 万行是 hc、Claude、omp、opencode、Mods 专用,不要。
- Android 主代码 13975 行。通用可搬约 3200 行:网络层与地址轮试(`net/AddressRotation.kt` 等)、配对与扫码(`PairPayload.kt` `QrDecode.kt` `ScanPairScreen.kt`)、Markdown 渲染(`ui/markdown/`,740 行)、通用组件(`Common.kt` 等)、流式文字与跟随滚动。要改写的骨架约 4200 行(`GrpcBridgeClient.kt`、`AppViewModel.kt`、外壳与导航);其余是 Herdr 专用(会话卡、终端、space、命令面板)。
- 机制:配对码是一行 JSON `{v, host, port, token, name?, hosts?}`,`hosts` 是 Mac 全部可连地址、按优先级排,手机挨个试、6 秒没就绪换下一个、连上的记住;令牌 32 字节随机数(64 位十六进制),文件权限 0600,每次调用放在 `authorization` 里常量时间比对;来源准入按 Tailscale(`100.64.0.0/10` 与 `fd7a:115c:a1e0::/48`,加 `tailscale whois`)→ 飞连隧道 → 局域网私网段排,每个地址起一个服务端、不绑 `0.0.0.0`,局域网与飞连两路只有「令牌 + 私网网段」两道(herdr ADR-0003、0004);keepalive 服务端 30 秒、客户端 15 秒,两端消息上限 32 MiB。
- 依赖:grpc-swift-2 2.4.4、grpc-swift-nio-transport 2.13.1、grpc-swift-protobuf 2.5.0、swift-protobuf 1.41.0、swift-nio 2.105.0;版本不配平会报「extra argument 'type'」;NIO 全家首编约 15 分钟。Android:AGP 8.9.1、Kotlin 2.2.20、Compose BOM 2025.10.00、grpc 1.57.2、grpc-kotlin 1.4.1、protobuf 4.29.1、minSdk 29;截图测试 roborazzi + robolectric,由 `@Preview` 自动生成。
- herdr 记下的坑(实施时照办):gRPC 不取消服务端处理任务,流必须在取消回调里结束,被取消时以 `UNAVAILABLE` 收尾而不是 OK(客户端把正常结束当终态、不再重开);Android grpc-java 在服务端优雅停机后在途调用永不结束,连接一离开 READY 就重开流;全局只留一条连接,换地址或令牌先关旧的;流式调用不设截止时间、加「首个事件 15 秒」闸门,一元调用设截止时间快败;明文流量只能在清单里全局放开,来源靠服务端准入挡。

### 2.2 Vela 的对话窗口有什么

- **消息列表**是 `ChatFeed`(`Sources/Session/ChatFeed.swift`)的 `messages`:行有用户的话(带来源)、主 Agent 回复(markdown)、工具调用、提示行、来源标签行、任务卡占位六种,输入另带「待发送 / 待处理 / 未处理」标记;还有正在流式写的草稿。投影行来自会话日志(`ChatProjection`),但草稿、各种提示行、「待发送」是 `ChatFeed` 自己的本地行(负数编号),标记要合 chat 与 inbox 两个投影再加运行器推来的「没回上」才算得出——只订阅投影会漏。对外是整表替换(`@Published`),没有增量。思考内容不上屏;标题栏的用量字串算好了(`ChatFeed.statusLine`)但窗口没显示。
- **按轮分组**在 `Sources/Vela/Chat/ChatTurns.swift`,纯视图逻辑:哪些行露在外面、组头写「已工作 N 秒 / 已处理」、工具按类别合组。
- **输入**:打字经 `InputEntries.typed` 发 `input.typed` 事件进事件总线,`MainAgentNode` 转成人说的话进插队格。权限档只管当面来的任务,当面与否看根事件是不是 `input.typed` / `input.utterance`(`Sources/Session/WorkerAgentRunner.swift` 的 `TaskOrigin`)。来源只有语音、打字、Webhook、定时、任务结果五种。
- **放行**:`TaskCardApprover`(`Sources/Session/TaskCardApprover.swift`)挂 `pending`,同一任务一次只挂一张,30 分钟超时按拒绝,运行被停按拒绝;**全程按任务号认,没有每次请求自己的编号**;状态浮窗恰好一件在等时也出按钮,本机两处先到者生效,后到的被静默忽略。
- **任务**:`TaskLedger`(`Sources/TaskBoard/`)有 `cardChanges()` 流,卡上有列、步进、经手记录、用量;对话窗口用的 `ChatFeed.TaskEntry` 是它的子集。停止任务走 `WorkerAgentPool.stopFromCard`。
- **命令**(`Sources/Vela/Chat/ComposerCommands.swift`):`/new` `/resume` `/stop` `/compact` `/settings` `/permission` `/model` `/effort` `/mcp` `/skills` `/tasks` `/pin` `/reload`;`$名字` 点名 skill 在服务端解析原文,客户端只要发原文。`/new` `/resume` `/compact` 在主 Agent 运行中答「正在进行」。
- **权限档** `PermissionState` 全机一份、只在内存、每次启动回「标准」,有 `onChange`。

## 3. 架构

### 3.1 模块与依赖

- 新库 `RemoteBridge`:gRPC 服务端、鉴权与准入、多网络监听、令牌与配对码。依赖 grpc-swift-2 一族与 swift-nio,不依赖任何 Vela 模块——它只认识自己定义的一组协议(会话、任务、放行、命令四块数据源),具体实现由组装根适配(ADR-0001:换实现只动模块与组装根;ADR-0022 第 1 条:自带网络基座的自成模块)。
- 新库 `RemoteBridgeProto`:proto 生成的 Swift 代码,单独一个 target,生成文件提交进仓(同 herdr)。
- 组装根 `Sources/Vela/Remote/` 写适配器:把 `ChatFeed`、`ChatTurns`、`TaskLedger`、`TaskCardApprover`、`PermissionState`、主 Agent 运行器与命令目标接到 `RemoteBridge` 的协议上,并做设置窗口的「手机」页。
- 外部依赖新增五个包,版本照 herdr 的组合起步;Vela 是 Swift 6.4 / macOS 27,组合要重新配平一次,首编时间与 `scripts/build-app.sh` 的构建时长会明显变长。

### 3.2 契约(`proto/vela/remote/v1/remote.proto`,包 `vela.remote.v1`)

示意,实施第 1 步定稿。四个服务:

- **对话**:打开一条流,首条是整份快照(对话编号、行、草稿、是否在跑、权限档、思考强度),之后是行的追加 / 改一条 / 删一条、草稿接字 / 重设、运行状态变化;换了一场对话(重新开始、切回)以 `UNAVAILABLE`(前缀 `conversation_switched`)结束,客户端重开。另有发送、停止、按编号往前翻页。
- **任务**:打开一条流,首条是全部卡片的快照,之后按卡覆盖;停止任务;按需取一步的全文。
- **放行**:待放行与已结束都在任务流上推;回答按请求编号。
- **命令**:新开、切回(先列可切回的对话)、压缩、重读配置、切权限档、切思考强度;列 skill 候选。结果照各命令现有的结果枚举原样回(`StartOverOutcome`、`ResumeOutcome`、`CompactOutcome` 等:完成、正在进行、没找到、没存上、没东西可压、失败带原因、已取消),「正在进行」以 `FAILED_PRECONDITION` 回、提示先停止。

行是结构化的:类型、来源、标记、正文、工具摘要与状态、任务号,以及**轮的分组**(属于哪一轮、露在外面还是收在组头里、组头文字与这一轮的开始时刻)。分组由 Mac 端用 `ChatTurns` 同一份逻辑算好下发,手机不另写一份(同一个视觉概念全应用一种做法);入账文本里「〔来源 · 标题〕」的写法在 Mac 端解析成字段,手机不再解析。

### 3.3 数据从哪来

- **消息列表订阅 `ChatFeed` 合算之后的那一层**,不直接订阅投影(第 2.2 节:本地行与标记只有它有)。`ChatFeed` 对外整表替换,适配器按行号算出增减改再下发;本地行的负数编号只在本进程内有效,所以快照带「代」(对话编号 + 本次启动编号),代变了客户端整份替换。
- **任务卡订阅 `TaskLedger`**:先发全部卡,再接 `cardChanges()`,推完整卡(含经手记录、用量)。
- 推流挂在主线程合并之后的那层;投影的回调在锁里同步执行,不在里面做 I/O。

### 3.4 手机来的输入

- 手机来的话由适配器调打字入口(`InputEntries`,入口节点 `keyboard`)发出,仍是 `input.typed`,事件体加一个 `via: "phone"`;事件总线照常盖打字入口的来源章,ADR-0023 第 7、8 条(可信与否看总线盖的来源、只有语音与打字两个入口节点能产出 `input.*`)不变。这样所有按事件类型判「当面」的地方(`TaskOrigin`、权限档、插队格)不用改,风险从结构上消掉,而不是在每个判断点补一个新类型。`RemoteBridge` 的适配器不自己当一个入口节点(路由表加载会拒绝)。
- `via` 写在事件体里,是自报的:它只决定来源标签与「待发送」行的来源显示,不参与信任与路由判断。打字入口里「待发送」行的来源现在写死为打字(`Sources/Vela/InputEntries.swift`),要按 `via` 显示;启动期先攒着的那段逻辑手机输入同样经过。
- 来源加第六种「手机」:`MainAgentNode` 按 `via` 记来源,入账文本写〔手机 · event:N〕,消息列表与会话日志的来源标签显示「手机」;从日志重建输入时要能把〔手机 · …〕解析回这一种来源(`ChatFeed.Source` 是 `Codable`,`MainAgentRunner` 里按标签反解)。主 Agent 的回应不在 Mac 上念,手机起的任务结果回来也不念(只有语音来的才念,ADR-0021 第 4 条)。
- 手机上的语音按钮照 Mac 对话窗口的做法:用手机系统的语音识别往输入框里听写,发送才发出;发出去是文字,来源仍是「手机」。

### 3.5 放行改成按请求编号

- `TaskCardApprover` 每挂一张卡发一个请求编号,结束时带原因推出:在这里答的、在别处答的、超时、运行被停。回答按请求编号,已结束的再答回「已结束」(`ABORTED`),不再静默忽略。
- Mac 端的任务卡与状态浮窗也改按请求编号答(同一个概念一种做法),先到者生效的规矩不变。手机上的卡三个按钮照 Mac:拒绝 / 放行 / 始终允许(没有可记的范围时不出第三个,ADR-0025),附上剩余时间。

### 3.6 传输与安全

- 搬 herdr 的整套:明文 h2c、每次调用验令牌、来源网段准入(Tailscale 加 whois / 飞连 / 局域网)、每个地址各起一个服务端、地址变化重听、keepalive 与 32 MiB 上限。默认端口 7791(herdr 占 7790,两者同机共存)。
- 令牌存 `~/.vela/remote-token`(0600,进 Vela 的数据根);「手机」页的「换令牌」生成新的、旧配对全部作废。
- 默认不监听(第 1 节第 9 条);打开后才按网络起服务端,关掉即全部停。
- 安全面写明:局域网与飞连两路明文,对话内容、任务步进里的屏幕文字在同一网段可被看到;拿到令牌、在准入网段里的设备就能当面驱动 Vela,手机端选「自动放行」时连放行都不问。这是第 1 节第 3、4 条选定的代价。

### 3.7 设置窗口的「手机」页

开关(监听与否)、二维码(配对码,纠错级 M)、在听的地址与各自的网络、连着的手机(来源地址、最近一次调用的时刻)、换令牌。照 `DESIGN.md` 与 ADR-0035 已有的设置页写法。

### 3.8 Android 端

- `android/`:Kotlin + Compose,包名 `com.gaozimeng.vela.android`;从 herdr 搬网络层、地址轮试、配对扫码、Markdown 渲染、通用组件与截图测试设施;页面按 Vela 重写:对话(消息列表按 Mac 给的分组画、输入框、语音按钮、命令弹窗、权限档选择器)、任务看板、设置(地址、重新配对)。
- proto 用 gradle 的 `sourceSets` 直接指向仓库根的 `proto/`,不用符号链接。
- 主题:`DESIGN.md` 的令牌生成 Compose 的主题文件(同 `DesignTokens.swift` 的做法,令牌变了重新生成、不手改);墨玻璃在手机上落成深色半透明,具体写进 `DESIGN.md` 补的手机端说明里。
- 后台:前台服务挂一条只收放行的轻量流,来卡弹通知、点开直达那张卡;App 回到前台时在放行流之外再开对话流和任务流(「完整的流」= 放行、对话、任务三条;放行流照用,不重开)。

## 4. 第一版范围

| 上手机 | 不上手机(原因) |
|---|---|
| 消息列表(含来源标签、三种标记、按轮分组、任务卡、压缩分隔行、出错提示)、流式草稿 | 思考内容(Mac 上也不显示) |
| 发送、停止、语音听写进输入框、`$名字` 点名 skill 的候选 | 标题栏用量(Mac 上也没显示) |
| 放行卡三选、剩余时间、后台通知 | `/pin`(窗口层级)、`/settings` `/model` `/mcp` `/skills`(打开本机窗口或 Finder) |
| 任务看板与任务卡(经手记录、用量、单步全文)、停止任务 | `/tasks`(Mac 上开关任务面板窗口;手机用自己的看板页代替) |
| | 小部件、平板布局(herdr 有,另票) |
| `/new` `/resume` `/compact` `/reload`、权限档、`/effort` | iOS |

## 5. 仓库与流程

- 目录:`proto/`、`android/` 新增,其余不动;`AGENTS.md` 补 Android 侧的规则(构建要的 `JAVA_HOME`、`ANDROID_HOME`,装机用 `adb install -r`,截图测试默认校验模式)。
- 钩子按改动的路径分流,判断写在 `.githooks/change-plan.sh`(改 `.githooks/` 后重跑 `sh .githooks/install.sh`):
  - `git feat-done` 的测试门禁:按分支相对 develop 改了哪些路径定跑什么——动了 `android/` 跑 gradle 的单元与截图测试;动了 `proto/` 两项都跑(先 `swift test`,后 gradle);只有确定无关的路径(`docs/`、除 `DESIGN.md` 外的 Markdown、`.claude/`、`.githooks/` 等)不跑;其余路径一律跑 `swift test`;一项都没命中就跳过门禁。
  - `post-merge` 的自动构建部署:这次合并的改动全在 `android/` 下才不跑 `scripts/build-app.sh`,其余照旧构建部署。Android 不自动装机。
- 编码期间只跑本功能的最小测试(Swift 用 `swift test --filter`,Android 用 gradle 的 `--tests`),全量只由门禁跑(同 `AGENTS.md`)。
- proto 生成:`scripts/gen-proto.sh` 生成 Swift(`protoc` 加 `protoc-gen-swift`、`protoc-gen-grpc-swift-2`,brew 装),Android 构建时由 gradle 插件生成。

## 6. 实施步骤

每步按组队流程(架构 → 编码 → 测试 → 评审),各自一个 `git feat` worktree,做完经 `git feat-done` 合并。

1. **仓库与门禁**:`proto/` 定稿第一版契约、`android/` 空壳能构建、钩子分流、`AGENTS.md` 补规则、`DESIGN.md` 补手机端说明并生成主题。
2. **RemoteBridge 骨架**:依赖配平,搬传输、鉴权、准入、多网络、令牌、配对;设置窗口「手机」页;一个只回版本号的调用跑通。
3. **Android 骨架**:搬网络层、配对扫码、主题、通用组件;扫码连上、显示连接状态。
4. **对话**:`ChatFeed` 适配与增量、按轮分组下发、手机来源与 `via`、发送与停止;手机端消息列表与输入框。
5. **放行**:`TaskCardApprover` 改按请求编号(Mac 端一起改)、推送与回答;手机端放行卡;前台服务与通知。
6. **任务看板**:`TaskLedger` 适配、停止任务、单步全文;手机端看板与卡。
7. **命令与输入辅助**:新开、切回、压缩、重读、权限档、思考强度、skill 候选;手机端语音听写。

## Consequences

- 路线图第 6 节删去「手机遥控」;第 3 节「还开着的」加一行。
- Vela 第一次开放从网络来、却按当面算的入口。Webhook 只绑 `127.0.0.1`,经隧道从外网来的也只算资料、按无人值守管(权限档固定「标准」);手机来的受权限档管,选「自动放行」时连放行都不问。安全面靠令牌、网段准入与默认不监听,局域网与飞连两路明文。
- 构建变重:新增 grpc 与 NIO 全家,首编估约 15 分钟(2026-12-20 实测:10 核的机器上冷编约 2.5 分钟,见实施记录第 7 条),`scripts/build-app.sh` 每次合并部署都会变慢。
- `TaskCardApprover` 的接口与 Mac 端两处放行按钮跟着改成按请求编号;来源多一种「手机」。`CONTEXT.md` 里写死「语音、打字」的词条随实施更新:「来源标签」(手机归指令一侧)、「权限档」与「始终允许」(只管当面来的任务);`Sources/AgentCore/PermissionState.swift` 文件头的注释同改。
- 仓库多一条 gradle 构建链,门禁按路径分流,Android 的改动不再触发 Mac 的构建部署。
- herdr 里搬来的代码从此在两处各自演进,不建共享包(两边的业务契约不同,共享的只有约 1200 行通用层,不值得为它跨仓)。

## 实施记录

1. **契约第一版定稿(2026-12-19,第 1 步;按第 3 条的拍板与两轮评审改过)**:`proto/vela/remote/v1/` 下按服务分六个文件,同一个包 `vela.remote.v1`(Android 包 `com.gaozimeng.vela.android.proto`):`common.proto`(传输、鉴权、「错误 → gRPC 状态码」全表、重试规矩、显示名约定,以及权限档、思考强度两处共用的类型)、`meta.proto`、`conversation.proto`、`tasks.proto`、`approvals.proto`、`commands.proto`,每个都在 500 行内。Swift 由 `scripts/gen-proto.sh` 生成全部文件(默认输出 `Sources/RemoteBridgeProto`,可传输出目录;生成前清掉旧生成物、没有 service 的文件不留空的 `.grpc.swift`、打印插件版本;本步没建 target、没提交生成代码)。每个调用上方写语义、首条事件、结束方式与错误。与第 3.2 节不同处如下,各带理由:
   - **五个服务**:`MetaService`(只回版本)、`ConversationService`、`TaskService`、`ApprovalService`、`CommandService`。版本调用单独成服务:第 2 步骨架只注册它就能跑通,数据源没接上的服务整个不注册(调用得 `UNIMPLEMENTED`);版本回复带 `contract_revision`,v1 内只加不改时客户端据此判断服务端认不认新字段。停止这一轮放在对话服务(`Stop`,等于 Mac 上按 Esc),不在命令服务。每个调用有自己的请求与回复消息(不用 `google.protobuf.Empty`),以后加字段不换签名。
   - **放行单独一条流**(改第 3.2 节「待放行与已结束都在任务流上推」;用户已拍板,见第 3 条):`ApprovalService.Watch` 首条是此刻在等的全部,之后是新挂出的与已结束的。前台与后台常驻通知用同一条,后台不必为了放行订阅全部任务卡;任务流只推卡,卡上的「等放行」列照旧由看板给。代价:前台开三条流(对话、任务、放行)。
   - **按请求编号寻址**:每张挂出来的卡一个 UUID,本次启动内与跨启动都不复用,客户端只原样交回;同一任务一次只挂一张;结束原因四种——经契约答的(哪台手机都算)、在 Mac 上答的、超时、运行被停,答了的另带是哪个回答。放行说明由 Mac 按 `GateReason` 拆成「问的话」与「命令块」,`always_scope` 缺省即不出「始终允许」;带任务说明与类型(后台通知写得出是哪件任务)、截止时刻,事件另带 Mac 的当前时刻,手机据此校正剩余时间。
   - **行带分组字段**:每行一个 `RowGrouping`——位置(散行 / 露在外面 / 过程)、轮号(轮首行的行号)、过程段号、工具组(组号、组头文字、图标类别);组头(还在跑、有没有最终回复、「已工作 N 秒 / 已处理」、开跑时刻)只挂在轮首行上,没有过程行的轮不出组头。分组变了(一轮跑完、最终回复定了)以改一条下发。为了不出半截的轮,首条整份与往前翻页都按整轮取:至少 limit 行(上限 500),起点挪到那一轮的开头。
   - **插入而非追加**:行的增量是「插在某行之后」(`RowAdded.after_id`),因为压缩的分隔行会插在列表中间;其余都接在末尾。行号只作标识,顺序以服务端下发为准;`after_id` 不在手里、插在最前而手里前面还有没翻到的、删的行不在手里,客户端都忽略。手里与新列表都有的行相对顺序一变,服务端必须改发整份,不拿插入与删除拼。代的对话编号为空表示还没接上对话,从空变成有值按 `conversation_switched` 结束流。
   - **草稿单独下发**:草稿不在行里,首条整份带一份,之后接字 / 整段重设;落定的回复以行的插入到来、草稿同时重设为空。
   - **发送可安全重试**:`SendRequest` 带 `client_request_id`(客户端每句一个 UUID),同一编号 10 分钟内去重:文字相同的不执行第二次,等第一次出结果后回同一个回复;文字不同的不执行,回 `INVALID_ARGUMENT`(`bad_request`)——回成功会掩盖客户端的 bug。重试规矩写在 `common.proto` 文件头:读类与幂等的调用可自动重试;`StartOver` `Resume` `Compact` `Reload` 不自动重试;`Answer` 重试遇 `ABORTED` 以放行流上的结局为准。
   - **错误**:status message 带前缀,同一前缀另放进 `google.rpc.ErrorInfo.reason`(domain `vela.remote.v1`);契约不 import `google/rpc`(protoc 不自带),两端用各自 grpc 库带的那份。做成了的命令结果(含「没东西可压」「被停止取消」,附 Mac 的那一句)进回复,没做成的用状态码——「正在进行」`FAILED_PRECONDITION`(`busy`)、没写完盘与压缩没成 `INTERNAL`、切回的对话不在或读不回来 `NOT_FOUND`、任务号格式不对与调用号为空 `INVALID_ARGUMENT`,其余兜底 `INTERNAL`(`internal`)。`/reload` 回 Mac 给的一句摘要;切回列表的时刻由 Mac 写好(`time_label`);skill 候选区分「还在读」与「确实没有」。
   - **任务卡**下发全字段(列、步进、经手记录、用量、捎话计数、失败原因),失败另带 Mac 拼好的那一句;卡带 `version`(最后一笔经手的 seq),客户端只收比手里新的。任务流首条有上限:全部没结束的卡 + 建卡最近的已结束卡至多 N 张(默认 50),更早的经 `ListFinished` 用不透明游标翻(服务端发 `next_cursor`、客户端原样交回,不由客户端拿手里最早的卡当起点;游标认不得回 `cursor_expired`,客户端重开任务流);流上的卡只带最近 20 步,全部步进经 `GetTask` 按需取。取一步全文按任务号 + 调用号,干活 Agent 的会话记录 id 不出 Mac。停止已结束的任务回 `FAILED_PRECONDITION`(`task_finished`),不像 Mac 按钮那样静默不做——手机要知道没停成。
   - **显示名由 Mac 下发**(第 3 条):来源、标记、看板列、经手记录随数据带中文名,权限档与思考强度在对话流首条带选项表(权限档有名字与说明,思考强度只有名字);枚举只拿来判断与选图标。放行的结局随 `ApprovalResolved` 带 Mac 写好的一句(`text`,如「已在 Mac 上放行」「超时按拒绝」),手机直接显示。来源加第六种「手机」。思考内容、标题栏用量、`/pin` `/settings` `/model` `/mcp` `/skills` `/tasks` 不进契约(第 4 节)。
2. **第 5 节钩子分流的措辞对齐实际做法(2026-12-19)**:门禁按分支改的路径分项定跑什么,确定无关的路径不跑、其余默认跑 `swift test`,判断集中在 `.githooks/change-plan.sh`;原写法「其余照旧只跑 `swift test`」没写出无关路径不跑与都没命中跳过门禁两种情形。
3. **用户对契约的拍板(2026-12-19)**:① 放行单独一条流,接受;② 显示名由 Mac 随枚举一起下发中文名(来源、看板列、权限档、思考强度等),手机不另写一份;③ 契约按服务拆成几个文件(公共类型一份,对话、任务、放行、命令、版本各一份,同一个包,放在 `proto/vela/remote/v1/` 下),每个文件都在 500 行内,`scripts/gen-proto.sh` 跟着生成全部文件。第 1 条已按此改写。
4. **留给第 4 步(对话)的注意**,本步不改代码:
   - `ChatFeed` 对外是整表替换,适配器订阅 `objectWillChange`,合并到下一拍再一次读 `messages`、`draftID`、`isRunning`(同一拍里的几次改动只算一次增量);下发行时剔除 `id == draftID` 的那一行(草稿单独下发)。
   - `ChatFeed` 要公开「当前对话 id」(代里的 `conversation_id`),现在只在它私有的 `Followed` 里。
   - 「已工作 N 秒」的计时(`TurnClocks`)现在是对话窗口的视图状态,窗口没开就量不到;要挪到组装根的一个共享对象,对话窗口与适配器读同一份,两边的组头才对得上。
5. **留给第 2 步(RemoteBridge 骨架)的注意**,本步不改代码:`Package.swift` 锁的运行库版本不能低于生成器版本——本机 protoc-gen-swift 1.44.0、protoc-gen-grpc-swift-2 2.5.0,swift-protobuf 与 grpc-swift-protobuf 锁的版本要分别不低于它们;生成代码提交进仓,锁了低版本要么把锁对齐上去,要么换旧插件把生成代码重出一遍(版本以 `scripts/gen-proto.sh` 每次打印的为准)。
6. **第 1 步落地(2026-12-19)**:钩子分流(第 5 节)、契约、手机端令牌、Android 空壳分四支合入 develop。契约是 `proto/vela/remote/v1/` 六个文件与 `scripts/gen-proto.sh`;手机端令牌是 `DESIGN.md` 的 `mobile` 一组,与 Mac 那份由同一条命令生成;Android 空壳在 `android/`(Gradle 8.11.1 / AGP 8.9.1 / Kotlin 2.2.20),protobuf 插件直接读仓库根的 `proto/`,截图测试默认校验基线。契约与令牌此前各自单独验过,三块是合在一起才第一次一起编的:gradle 生成五个服务的桩,Kotlin 编译与单元测试通过。格式检查(spotless / ktlint)原本会管到生成的 `DesignTokens.kt`、嫌它的常量名不是大写蛇形——生成物不归格式检查管,已把它排除在外,对错由 Mac 侧的生成比对测试保证。`DesignTokens.kt` 只是纯常量,Compose 主题在第 3 步包一层;Swift 侧的 `RemoteBridgeProto` target 与生成代码在第 2 步建。手机专用记号 `mobile`、手机页面的纯黑底 `backdrop`、配套组件 `mobile-page` 三个名字是实施时起的,用户还没过目。
7. **第 2 步落地(2026-12-20,RemoteBridge 骨架)**:依赖、两个模块、服务端通用层、设置窗口「手机」页都已合并;手机端(第 3 步起)还没开始,现在打开开关,手机连上来只能对上版本。
   - **依赖与生成代码**:grpc-swift-2 2.4.4、grpc-swift-nio-transport 2.13.1、grpc-swift-protobuf 2.5.0、swift-protobuf 1.44.0、swift-nio 2.106.1,全部锁死版本(第 5 条的要求满足)。契约生成的 Swift 代码提交进仓(`Sources/RemoteBridgeProto/vela/remote/v1/`,约 1.07 万行);对账测试 `GeneratedCodeMatchesProtoTests` 逐个服务比对 proto 与生成代码的全名和方法清单,改了 `proto/` 没重新生成、或新增了服务没列上,都会红。含 grpc 与 NIO 全家的首次整体构建在这台 10 核的机器上实测约 2.5 分钟(冷编),不是 Consequences 里估的 15 分钟。
   - **模块与对外接口**:`RemoteBridgeProto` 只有生成代码;`RemoteBridge` 不依赖任何 Vela 模块。组装根只认 `RemoteServing`(`status`、`onStatusChange`、`setListening`、`rotateToken`、`pairingCode`);状态是纯值 `RemoteStatus`(没在监听 / 正在监听 / 想听但听不了,加在听的地址与调过用的手机)。以后各步的服务经构造参数 `extraServices` 加进来,每次起服务端时算一遍。装配在 `AppEnvironment`:`RemoteBridge(version:tokenURL:deviceName:)`,令牌落在 `~/.vela/remote-token`;「手机」页的数据 `PhoneSettingsModel` 只经它。
   - **搬来的通用层**:传输(明文 h2c;服务端 PING 30 秒、超时 20 秒、允许客户端 10 秒一次的空闲 PING;收方向 32 MiB;每个可连地址一个服务端,不绑 `0.0.0.0`)、令牌(32 字节、权限 0600(读到被改宽过的文件也收回来)、常量时间比对、令牌先于来源)、准入(Tailscale 网段加 `tailscale whois`;飞连与局域网只认 IPv4 私网三段)、监听方案(自动判本机在哪些网上;写死的地址得是本机的;空方案当 `.blocked`,不像 herdr 那样崩溃)、重听(先起缺的再停多的)、地址变化重判(`SCDynamicStore` 加节流)、代校验(关掉之后晚到的重判起不回服务端)、配对码与二维码。
   - **相对 herdr 改了七处**(回环档、whois 超时、清单清扫三件是子代理交付时列出的待定点,其余是合并后通读时发现的):
     1. **鉴权与准入没有「关掉」的档**:起服务端的鉴权配置、鉴权配置里的准入都是必填;每种网都有准入,新加「本机」一档(只放行回环)。测试要全放行,用测试目标里自己的替身。
     2. **监听地址只记「在哪种网上」**(Tailscale / 飞连 / 局域网 / 本机),鉴权与「手机」页都按它写。herdr 把「种类」和准入档分开记;照搬时局域网地址会按准入档写成飞连。
     3. **whois 子进程的超时**:到点先让等结果的一方带着超时错走人,再 `SIGTERM`,一秒没退就 `SIGKILL`。herdr 没有超时;搬来的第一版只发 `SIGTERM`,子进程无视它就一直挂着。
     4. **「连着的手机」会翻**:5 分钟内有调用算连着,30 分钟没调用从清单去掉;监听期间每 30 秒清一遍(间隔可注入),有手机翻了线就再报一次状态。没有这一笔,手机断了以后标签会一直挂着。
     5. **想开但听不了时地址监视也留着**,网络一变自动再试,不用再动开关。
     6. **换令牌不清「在听的地址」**(重起前后听的是同一批地址;清了页面会闪一下)。
     7. **拒绝按契约回**:状态码与 message 前缀照 `common.proto` 的错误表(`unauthorized` → `UNAUTHENTICATED`,`not_admitted` → `PERMISSION_DENIED`),另带 `ErrorInfo`(domain `vela.remote.v1`);herdr 的版本响应头删掉,版本走 `GetVersion`。
   - **「手机」页**:排在「Webhook 与定时」之后。开关「允许手机连接」(记在设置里,重启照旧;默认不开;关掉只是不再接受新连接,已经连着的连接空闲下来一分钟内回收)、没听成的原因、配对二维码与在听的地址、连着的手机、「换令牌」(先确认)。二维码四周留 4 个模块的静区,按屏幕倍率出整数像素,大小随配对码长短变(实测:一个地址 177 点、两个地址 201 点、三个地址 213 点见方)。每个模块 3 点是直接写的数,不在 `DESIGN.md` 的刻度里:间距最小一档是 4 点,取它的话典型配对码要 236–284 点,设置窗口(默认 640×460)一屏放不下整张码;同任务卡停止按钮 28pt 点击区的先例(ADR-0027 第 10 节),不属于字号、圆角、白阶三类。页脚照第 3.6 节写明不加密的代价,并写明手机端还没做、现在只能对上版本。
   - **测试**:远程服务 100 条(12 个套件),服务端只绑回环、端口由内核分配、网络事实与时间全部注入,不碰真网卡、不发真实网络请求;契约对账 2 条;「手机」页的数据 5 条、接线 2 条(页序;二维码画出来解得回原文)。
   - **评审**(2026-12-20,一轮,独立评审员只读;裁决「有条件通过」,修完复核一次「通过」):鉴权与准入的主路径、监听地址的来源、状态机的几条时序逐条核实过,没有绕过。按意见改了五处:① 起服务端失败的那一次先关监听再拆任务(只取消任务关不掉已经 bind 上的监听,会留下一个占着端口、状态却报「起不来」的服务端);② whois 看门狗记下「进程已退」,退出回调抢在装任务之前跑过时不再装任务(否则到点会对一个可能已被复用的 pid 下手);③ 读已有令牌时把权限收回 0600;④ 二维码每个模块从 4 点改成 3 点(评审指出数字写小了;实测 4 点时 236–284 点,设置窗口一屏放不下);⑤ 开关的说明改成实际行为。评审有一条提错(把 `first(where:)` 当成多余的写法;那里返回的不是数组,去掉条件编译不过),没有采纳;两条不修的记进下面「留给后面几步的」③ 与 ⑥。
   - **没验的**:真实网络下的全部——`SCDynamicStore` 的地址变化真的触发重判、真实 `tailscale whois`、飞连与局域网来源的准入、系统防火墙第一次监听的弹窗、GUI 进程里 tailscale 二进制的自动定位、keepalive 对真客户端的表现;「手机」页的上屏观感;Android 客户端读错误详情(第 3 步)。
   - **留给后面几步的**:① `tailnetUser` 没地方配,whois 现在只认「在我的 tailnet 里的设备」,不认「我自己账号的设备」;② 端口写死 7791,页面不给改;③ 端口被占要等约 6 秒(5 次整体重建)才落 `.blocked`;套用监听方案的两件事没有排成一次一件(比如重听途中换令牌),撞同一个端口时靠这 5 次重试的窗口自愈,过了窗口要等下一次网络变化;④ 新地址起不来而旧地址还在听时,状态仍是「正在监听」,页面上看不出有地址没起来;⑤ 关掉监听走的是优雅停机,只关监听、不断开已经连着的连接;现在只有一次性的调用,连接空闲就回收,但第 4 步起对话、任务、放行三条流常开,那时要做成真的断开;⑥ whois 子进程自己再拉起孙进程并继承写端时,读它输出的那个线程会等到孙进程也退出(等结果的一方不等;`tailscale` 不这么做);⑦ 第 4 条留给对话那一步的注意不变。
8. **第 3 步落地(2026-12-21,Android 骨架)**:手机端从空壳变成能配对、能连的骨架——扫码配对页、配对存储、到 Mac 的连接、连接状态页,三笔提交合入 develop;发话、放行、看任务留到第 4 步起。全部由 ZCode 在一个会话里做(地基、数据与网络层、页面顺序写),评审交独立的子代理。
   - **搬来的与重写的**:二维码解码 `QrDecode`、配对码 `PairPayload`、地址轮试的取值(6 秒换地址)与 CameraX 取帧自 herdr 搬来;连接的状态机、三个页面、主题与控件按 Vela 重写。没搬的:对话与 widget 界面、`BridgeEvent` / `ProtoMapping`(契约不同)。
     1. **二维码解码改了一处**:字节段按 UTF-8 严格解,解不出来才用 zxing 猜的字符集。Mac 的码是系统出的 UTF-8、不带字符集声明,herdr 原版让 zxing 猜(只猜得到 ISO-8859-1),中文的机器名会读成乱码。测试里 zxing 自己造不出这种码(中文在造码时就被换成「?」),所以这条是手搭解码结果钉的。
     2. **配对码的判定与 Mac 端对齐**:kotlinx.serialization 默认把带引号的数字也当整数收下(`"port":"7791"`),Mac 端的系统解码器不收。先按 JSON 的形状查一遍类型(整数不带引号、字串、字串数组),再解;两端持同一份样例。
     3. **没有 `grpc-inprocess` 这个依赖**:grpc 1.57 里进程内的服务端与通道随 `grpc-core` 一起来(应用本来就间接依赖),单独的 artifact 是之后才拆出来的。
   - **连接(`net/GrpcRemoteLink`)**:按优先级挨个试地址,一个地址 6 秒没就绪换下一个;一轮都没成报「连不上」,歇 5 秒起翻倍、封顶 30 秒重来(第一轮过完后保持「连不上」,直到哪个地址真的连上,状态点不来回跳);再调一次 `start` 等于立刻重来。连上后调 `GetVersion` 对版本(截止 8 秒),之后每 20 秒对一次。令牌不对(UNAUTHENTICATED)停下等重新配对;来源被拒(PERMISSION_DENIED)与 MetaService 没注册(UNIMPLEMENTED,Mac 上的版本更旧)留在通道上接着对,换网后自己恢复。用底层的 `ClientCall` 而不是阻塞桩,取消时把在途调用一并取消;回包要自己 `request(1)` 才会送来,这一处是测试抓到的(漏了的话成功响应永远不送达,真机上停在「连接中」)。对上版本的那个地址写回存储、下次排最前;地址只是换了先后不算换配对,不重连。
   - **页面与前后台**:开始页(帆形标记、一句说明、「扫码配对」)、扫码页(方框里取相机;相机权限第一次被拒还给「再试一次」,彻底被拒只剩「打开设置」;扫到别的码给一句琥珀色的提示,3 秒后收;版本更新的码提示先升级)、连接状态页(机器名、状态点与一句话说明、连到的地址 / Mac 上的 Vela 版本 / 契约修订,按状态给「重试」或「重新配对」;「解除配对」在右上角,先在原处问一句,不用弹窗)。回到前台就连,退到后台就停;配对与前台两样里后到的那个负责补上——冷启动时「回到前台」的回调先于配对读盘,只靠回调的话一次也不会连(真机上抓到的,补了四条测试钉住)。
   - **主题与控件**:生成的 `DesignTokens.kt` 外面包一层 `VelaTheme`(颜色、八档字、圆角刻度、动效都只从令牌取;关掉 Material 的水波纹)。图标是 Material Symbols Rounded 经 `android/scripts/export_material_symbols.py` 导出的 `ImageVector`(字重跟图标档走),不打包字体;帆形标记是白色矢量,与应用图标、菜单栏图标同一条路径(三处手抄互认)。胶囊按钮与图标按钮外面是 48dp 的透明触控区,按下整颗变淡 0.65 带短淡入;玻璃卡是一层白阶、一圈细边、卡顶一道受光(与 Mac 的 `GlassStyle` 同一张方子)。本步的页面都不滚动,卡底下没有东西,没有做模糊。
   - **测试**:JVM 单元测试 53 条——配对码 9、配对存储 8、通道参数 2、二维码解码 7、连接的八种走向 8(进程内的 gRPC 服务端当 Mac,不发真实网络请求;换地址的等待与核对间隔调小)、视图模型 13(页面怎么翻、扫到的码怎么处置、前后台与配对先后到的四种组合)、状态文案 6;截图回归 9 张(开始页、连接状态的五种、扫码页的三种;预览写在 `ui/Screenshots.kt`,由预览扫描生成测试)。连接那几条带时序,连跑三遍都过。
   - **调试钩子**:debug 包里多一个 `DebugPairActivity`(release 包没有),经 adb 的 extras 把一份配对直接存下来再进主界面,不用扫码;用法写在 `android/README.md`。
   - **真机验到的与没验到的**(手机是一台 Android 11 的坚果,序列号 `1bef2518`):验到的——装包、启动不崩、钩子把配对写进了盘(文件 126 字节)、冷启动不连的 bug;没验到的——连接本身、三个页面的上屏、真实扫码、CameraX 取帧。那会儿手机锁着屏、亮屏几秒就又睡下去,应用在锁屏后面进不了前台的路径,Mac 这侧一个连接都没等到。验证用的 Mac 端服务是一份临时测试,只在回环地址上听、令牌放 `/tmp`(没读 `~/.vela` 下的真令牌),验完停掉、临时文件删掉、手机上的临时配对清掉(`adb shell pm clear`)。真令牌的配对与上屏留给用户:解锁手机、打开 Vela、对着 Mac 上「手机」页的二维码扫。
   - **留给后面几步的**:① 浮在滚动内容上的层(顶栏、面板)怎么糊身后,第 4 步做对话页时定;② 连接状态页只是骨架的主页,第 4 步起对话页成为主页,它退成「连接状态」入口或并进设置;③ 从 adb 再 `am start` 一次主界面会多一个实例(`DebugPairActivity` 起主界面时没带 `FLAG_ACTIVITY_CLEAR_TOP`),从桌面图标启动不会,钩子只进 debug 包,先不动;④ 「连着的手机」在 Mac 那边现在靠 20 秒一次的对版本撑着,第 5 步起前台服务常驻后口径要重看;⑤ 截图基线是 Robolectric 画的,字体与真机不同,只守布局与用色,不守字形。
