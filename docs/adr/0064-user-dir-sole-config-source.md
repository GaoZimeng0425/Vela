# 身份与路由表:出厂配置只在初始化时写进用户目录,运行时只读用户目录

2026-12-31。用户原话:「所有的 agent 都应该通过配置表+路由表让其他 agent 知道彼此身份, 内建身份也应该是注入到配置+路由表的」;对照方案后定了三条:「main 是特殊的, 唯一的内置, 可以特殊处理, 不是身份+路由表. 但其他 agent 得知道 main 的存在」「默认表存在的唯一目的就是初始化的时候复制到用户的目录里, 如果用户目录里没有就不能使用路由功能, 运行从来不应该看默认表, 身份也一样, 都有的配置都是唯一数据源」「所有的内置的配置, 都是为了初始化的时候放在用户目录里」;另定「rewrite 我觉得可以删了」。**状态:四批 2027-01-02 都已做,见文末「实施记录」;下面「Vela 现在怎么做」说的是本篇之前。** 改写 ADR-0016(用户 agent 配置)、ADR-0023 第 9 节第 4 条(路由表放哪)、ADR-0037(主 Agent 的配置)、ADR-0038(Agent 配置设置页)里「内建的在运行时生效、用户文件覆盖它」那部分,其余不动。对照过 DSH。

## 背景

「有哪些 agent、谁被什么叫醒」由两样配置决定:身份(`AgentProfile`,见 `CONTEXT.md`)和路由表(「哪类事件交给哪个节点」)。现在两者都是两套并存:代码里的内建一份在运行时生效,`~/.vela/` 下用户的文件存在就替换或覆盖它。后果:

- 用户想改一条路由,得把出厂那张表整个抄一遍(整份替换);出厂每变一次,抄本就落后。想加一个自定义身份,也得先有这份抄本再往里补它的路由。
- 内置身份的定义在代码里,用户目录里只有自己改过的那几个字段;出厂身份一更新,没改的那些字段跟着变,用户不知道。
- 删一个出厂身份要动代码里二十来个文件,测试里另有二十来个文件拿它当「第二种身份」的例子,手机端还写死了一张种类对照表。
- 帮助文档教「让某个 Webhook 直接给 desktop」的写法(加一条 `webhook.名字 → desktop`),按现行匹配规则会让主 Agent 和 desktop 同时被叫醒——通配的 `webhook.* → main` 照样命中。

## DSH 怎么做

- 角色预设是一份声明:一组插件,各带工具、提示词段、人设行(`packages/preset/agent-preset`、`packages/preset/persona`)。出厂四份在包里的补丁文件里(`packages/bundle/web-app/presets/`:`chat`、`ptc`、`standard`、`minimal`),运行时默认用 `ptc`(`packages/bundle/web-app/cordis.patch.yml`);用户在编辑器里改的按 id 覆盖那几行(见 `chat.patch.yml` 文件头注释)。
- 没有 Vela 这种路由表:定时建会话时指定预设(`packages/schedule/schedule` 的 `agentPreset`),Webhook 同时指定预设与权限预设(`packages/experimental/webhook`),聊天入口每个来源固定一个预设(`packages/experimental/im`)。
- 让 agent 知道彼此:子代理目录投影加 `list_agents`,委派时可用 `allowedAgentPresets` 限定(`packages/subagent`)。

即 DSH 也是「内置的在运行时生效、用户覆盖」,与本篇原则相反。

## 别家的现成做法

OpenClaw 与本篇同向:「If you configure nothing, OpenClaw runs one agent named `main`」(`docs/concepts/multi-agent.md`);身份是配置里的一张表(键即 id),入口到身份是另一张独立的表(bindings),配置文件是唯一来源,废弃写法由它的 doctor 迁移成显式配置;「You cannot delete the only configured agent」(`docs/cli/agents.md`)。

## Vela 现在怎么做(本篇之前)

- **身份**:内建三份是代码常量(`Sources/Session/AgentProfile.swift` 的 `main`、`desktop`、`rewrite`);`~/.vela/agents/<id>.json` 与内建同名就按字段覆盖、没写的沿用内建,新身份必须有 `summary` 与 `systemPrompt`(`Sources/Vela/Agents/AgentProfileStore.swift` 的 `load` 与 `resolve`)。主 Agent 单独存在 `Loaded.main`,`id == AgentProfile.mainID` 走单独分支(`loadMain`)。设置页保存只写与内建不同的字段,理由写在 `Sources/Vela/Agents/AgentProfileFile+File.swift`:内建以后更新了,没改的那些跟着变。
- **路由表**(`Sources/EventCore/RouteTableLoader.swift`):三态——没有用户表用内建默认表;`~/.vela/routes.json` 存在就整份替换(ADR-0023 第 9 节第 4 条,2026-12-10 拍板);读不出或有错沿用上一份有效的表(启动时即默认表)。默认表由代码按身份清单生成(`Sources/Vela/BuiltinRoutes.swift` 的 `defaultTable(workers:)`)。插件与定时请求两类路由靠「用户表完全没提这个前缀才补」在运行时补上(`Sources/Vela/Plugins/PluginRoutes.swift`、`Sources/Vela/Triggers/ScheduleRoutes.swift` 的 `completing`)。匹配是精确与通配同时命中都投(`Sources/EventCore/RouteTable.swift` 的 `targets`)。设置页没有路由表界面,只能改文件。
- **内置 skill**:`vela-help` 是代码里的多行文本,不占文件,用户放了同名的用他的(`Sources/Vela/Skills/BuiltinSkills.swift`)。
- **别的 agent 怎么知道有谁**:派活工具定义里的「能派的活」由身份清单与路由表现拼(`Sources/Vela/MainAgentTools.swift` 的 `specs(kinds:)`,清单来自 `AgentAssembly` 的 `dispatchableKinds`),但不含主 Agent;干活 Agent 的提示词里写死了「主 Agent」与捎话地址 `main`(`Sources/Session/WorkerPrompts.swift`),主 Agent 的提示词里写着 rewrite 的例子(`Sources/Session/MainAgentPrompt.swift`)。
- **定时项没有「由谁跑」**(`Sources/Vela/Triggers/TriggerConfig.swift` 的 `ScheduleTrigger`),到点一律交给主 Agent;直通机制已有(`Sources/Vela/WorkerAgentPool+PassThrough.swift`,路由规则 8)。
- **手机端**任务种类的叫法写死在 Android(`android/app/src/main/kotlin/com/gaozimeng/vela/android/tasks/TaskBoardModel.kt` 的 `taskKindLabel`:desktop、rewrite 两项)。
- **只做一次的初始化有先例**:首次启动把旧格式的会话记录转成事件日志,做过记在偏好里(`Sources/Vela/AppEnvironment.swift`,`sessionUpgradeDoneKey`)。

## 决定

### 三条原则(用户 2026-12-31 定)

1. **main 是特殊的、唯一的内置**:主 Agent 留在代码里,保持现在的特殊处理(一场长期对话、固定一份、`main.json` 可覆盖,ADR-0037 不变),不拉平成配置表里的普通一行。别的 agent 必须知道它的存在。
2. **用户目录是唯一数据源**:运行时只读 `~/.vela/` 下的文件;没有合并,没有回退。
3. **内置配置只为初始化存在**:出厂的身份、路由表、skill,唯一的用途是初始化时写进用户目录。

### 落实(按推荐定;用户 2026-12-31 回「没有(要改的), 开始」,未逐条过目)

1. **内置配置收成三样,都只用于初始化**:出厂身份模板(只有 `desktop` 一个)、路由表的生成规则(公共部分加「每个身份六条」)、`vela-help` 的正文。留在代码里(多行文本与一个函数),不引入打包资源。`desktop` 的系统提示词与主 Agent 共用的那一段(`WorkerPrompts.operating`),模板里用占位符,写文件时展开成全文,由测试钉住它与代码里那一段一致。
2. **首次启动写全套**(在 `VelaHome.prepare()` 之后、读身份之前):`~/.vela/agents/desktop.json` 不存在就写成完整定义;`~/.vela/routes.json` 不存在就按 `~/.vela/agents/` 里的身份清单生成一份完整的(含插件、定时请求两类路由);`~/.vela/skills/vela-help.md` 不存在就写一份。只写不存在的文件。
3. **升级只补本版新增的**:内置配置带一个整数版本号,记在 `~/.vela/seed-version`(原定记在偏好里,2027-01-02 改,见「修订」);版本变了就跑这一版的迁移步骤,一次性,补完提示补了什么。已有的文件一个字不改——用户删掉的东西不会被补回来。本版的迁移两件:把覆盖格式的身份文件填成完整文件(见 7);给已有的 `routes.json` 补上插件与定时请求两类路由。
4. **路由表运行时只读 `routes.json`**:`RouteTableLoader` 去掉「默认表」这一态。
   - 文件不存在:装空表(所有事件只记录不投递),路由功能停用,提示「routes.json 不存在,Agent 功能已停用」。听写不走路由,不受影响。
   - 文件有错:同样停用,提示首条错误与总条数。不再有默认表可退。
   - 运行中改坏了:沿用改坏之前内存里那份并提示(保留现在的行为——那份曾是有效的用户文件)。
5. **插件、定时请求两类路由不再运行时补**:去掉 `PluginRoutes.completing` 与 `ScheduleRoutes.completing`,改由初始化与迁移写进文件。
6. **匹配加一条窄规则**:一条精确路由(`schedule.名字`、`webhook.名字` 这种只认一条事件的写法)把某类事件交给主 Agent 以外的身份时,「同一事件的通配路由交给主 Agent」那一条对它不再生效。只收窄指向主 Agent 的通配路由;看板那条 `task.* → board` 的目标不是主 Agent,不受影响。现有一条测试钉着「精确与通配到不同节点都投」(`Tests/EventCoreTests/EventHubTests.swift` 的 `dedupPerNodeAndExactPlusWildcard`),它的精确路由目标是主 Agent,结果不变。
7. **身份文件是完整定义**:去掉「同名覆盖内建」「沿用内建」「只写与内建不同的字段」;`AgentProfileStore.resolve` 的 `builtin` 参数与 `Loaded` 里的 `overridden` 一并去掉。新身份必须有 `summary` 与 `systemPrompt`(不变)。`main.json` 仍可覆盖主 Agent(不变)。迁移:只写了几个字段的旧文件,用当时内建的值填成完整文件,用户写过的字段原样保留。
8. **删 `rewrite`**:出厂不再带;已有用户目录里的 `rewrite.json` 经 7 的迁移后是用户自己的身份,留着,要删用 9 的「移除身份」。连带:主 Agent 提示词里 rewrite 的例子删掉(带选区说话时的改写,由主 Agent 自己打字替换或派给电脑操作身份);`WorkerPrompts.rewrite`、`AgentProfile.rewrite` 删;思考自测里涉及它的两道题(`Sources/Session/AgentBenchTasks.swift`:M03 派给它,M04 期望回答里提到改写)与设置页预览样例不再用 rewrite;Android 的 `taskKindLabel` 去掉 rewrite 一项;测试里拿 rewrite 当「第二种身份」的地方改用测试里自定义的身份。`JournalEntry.rewrite` 是旧「改写快路径」的会话记录类型,与这个身份无关,不动。
9. **加身份、移除身份**:设置页新建身份时,自动把它的节点与六条路由写进 `routes.json`;手放了文件而路由没写的,设置页提示并可一键补。新增「移除身份」:删文件,同时删 `routes.json` 里它的节点与路由;它还有在跑的任务时沿用现在的做法(跑完才断开,见 `WorkerReloadGoneTests`)。
10. **设置页加「路由表」一页**:看生效的表(节点与路由),看校验出的错,补缺失的系统路由,清掉引用了不存在身份的节点与路由。手改文件仍然正式,热重载不变。
11. **别的 agent 知道 main**:注入提示词的「身份清单」由程序解析配置生成——第一行是主 Agent(它是什么、捎话地址是 `main`),后面是各干活身份(编号与一句话说明)。干活 Agent 提示词里写死的 `main` 与身份名改成从这里取;「主 Agent」作为称呼保留。主 Agent 仍不能被派活(没有 `task.main` 的路由)。
12. **定时的事由谁跑**:就是 `routes.json` 里的一条精确路由(`schedule.名字 → 身份`);定时项不另存字段。设置页的定时表单加一个下拉(默认主 Agent),保存即改 `routes.json`。主 Agent 的建定时工具不带这个。直通的结果照旧回主 Agent;推送照 ADR-0061——直通那一轮主 Agent 不经手、不推,活做完回到主 Agent 的那一轮照推。
13. **`vela-help` 落成文件**:`~/.vela/skills/vela-help.md`,初始化时写;去掉「不占文件、同名用用户的」那套(`BuiltinSkills` 的 `builtin:` 占位地址)。帮助文档改写:路由表一节从「整份替换默认表,没必要别建」改成「它就是全部路由」,身份一节从「覆盖内建、只写要改的」改成「每份是完整定义」。
14. **ADR-0047 的两个键**(`model`、`effort`)随身份这一批一并落地,内容不变。

## 照搬哪些、哪里有意不同

- 照搬 DSH:一个身份是一份声明,出厂与用户是同一种格式;派活工具的定义由身份清单动态生成(Vela 已是)。
- 照搬 OpenClaw:默认只在「什么都没配」时兜底成一份初始配置,之后配置文件是唯一来源;加身份时它的绑定(路由)一起写。
- **有意不同**:DSH 运行时看内置预设、用户编辑按 id 覆盖;Vela 按原则 2、3 运行时不看内置。理由是用户要的:看到的配置就是生效的配置,出厂变了不悄悄改变已有安装的行为。
- 没照搬的:OpenClaw 的入口绑定表(按渠道、账号匹配)——Vela 的事件路由表已经更通用。
- 更简单的现成做法:初始化与迁移照「首次启动只做一次」那套记一个标记(标记放用户目录,见「修订」),框架只有「有序步骤 + 版本号」。

## 代价

- **一个写坏的 `routes.json` 会让 Agent 功能整个停住**,直到改好(原则 2 的直接后果)。设置页那一页与启动提示是为了让人马上知道错在哪。
- **升级靠迁移**:以后每加一个出厂身份或一类系统路由,都要写一步迁移;忘了写,老用户就没有。
- 用户看不到「出厂默认」作参照:帮助文档要附一份出厂路由表的样例。
- 出厂模板留在代码里,用户要看「出厂的 desktop 长什么样」,看自己目录里那份初始化出来的文件。

## 没做的(留给后面)

- 目标(一件要跨很多轮才做完的事,照 DSH 的 goal 加续行驱动)另写。
- 不加「只读身份」(用户 2026-12-31:「为什么要有这个身份, 没必要啊」);需求表里「只看的例程不给动手的工具」等做「盯着的事」时再定,需要的话是用户自己目录里的一份配置。
- 主 Agent 的特殊处理保留(原则 1)。
- 出厂模板做成安装包里的文件;路由表的图形化编辑(只做看、报错、补缺失、清失效)。
- 手机端任务种类的叫法改由 Mac 下发(本篇只去掉 rewrite 一项)。

## 估算(粗估,按最近三批的实际体量推:ADR-0046 定时 21 个文件 +1127 行,ADR-0052 待办首批 14 个文件 +1085,ADR-0063 问卡 26 个文件 +882;没有逐文件核)

| 批 | 做什么 | 产品代码 | 测试 |
|---|---|---|---|
| 1 | 初始化与迁移(决定 2、3、13) | 约 6 个文件,加 250 减 80 | 加 200 |
| 2 | 路由表(决定 4、5、6、10) | 约 10 个文件,加 450 减 200 | 加 400 减 100 |
| 3 | 身份(决定 7、8、9、11、14) | 约 25 个文件,加 500 减 450 | 加 400 减 500 |
| 4 | 定时的事由谁跑(决定 12) | 约 7 个文件,加 150 | 加 200 |

一批一个分支,合并一次;每一批都是跨模块改动,按 `AGENTS.md` 评审一轮。

## 修订(2027-01-02,架构师审查后):分批

上表的批次内容改成下面这样(代码量估算不重估):

| 批 | 做什么 |
|---|---|
| 1 | 版本化的初始化框架 + 决定 13(`vela-help` 落成文件)。`routes.json` 与身份文件这一批一律不写、不改 |
| 2 | 路由表全套(决定 4、5、6、10;决定 2、3 里写 `routes.json` 的部分),加上把现在运行时补的四类路由写进文件,按现行代码的补法顺序:外部 agent → 插件 → 定时请求 → 梦境 |
| 3 | 身份全套与迁移(决定 7、8、9、11、14;决定 2、3 里写身份文件的部分) |
| 4 | 定时的事由谁跑(决定 12) |

两处定法:

- **版本标记**放 `~/.vela/seed-version`(一个整数的纯文本),不放偏好。理由:它记的是这个用户目录的状态,目录删了重来、换机器搬过去时标记要跟着走。
- **帮助文档的升级**:代码里按版本存着历版出厂全文的 SHA-256。版本升高时,盘上内容仍等于某个出厂版本就换成新版;用户改过的不动;用户删掉的不补回。改了正文要添一行哈希并提高版本号,忘了由测试拦下。

### 第 2、3 批要注意

- 迁移改写 `routes.json` 前先备份,原子写;原文件读不出就不写,也不记版本。
- 改写身份文件保留原权限。
- 有 `rewrite` 路由节点但没有 `rewrite.json` 的安装要处理(删掉出厂的 `rewrite` 后,这个节点没有身份可对)。
- `dream` 加进 agent 的保留名。
- 外部 agent 的启动命令按 ADR-0072 不进配置文件。它们是否像主 Agent 一样整个身份留在代码里,待用户定。
- 决定 3 的「补完提示补了什么」:第 1 批没有可提示的(只写一篇帮助),框架还没有这个出口,由第一个要提示的批次加上。

## 实施记录

### 第 1 批(2027-01-02)

- `Sources/Vela/Seed/HomeSeed.swift`:有序步骤 + 整数版本号(现为 1),目录可注入,`VelaApp.init` 里紧跟 `VelaHome.prepare()` 调用。记下的版本小于当前版本时跑全部步骤,每步拿到记下的版本;全部成功才写标记,失败记调试日志、下次启动整轮重来。标记读不懂时什么都不做(当成没初始化过会把用户删掉的补回来)。
- `vela-help` 写成 `~/.vela/skills/vela-help.md`:已有同名的(单个文件、链接或 `vela-help/SKILL.md`)不动。去掉 `builtin:` 占位地址、skill 库里的内建拼接和设置页里的内建清单,`SkillLibrary` 只剩一个读目录的 `load`。它从此和别的 skill 一样出现在设置页,可改可删。

### 第 2 批(2027-01-02)

- 初始化版本升到 2:`HomeSeed+Routes.swift` 加 `routes` 一步。没有 routes.json 就按当前身份清单写完整的一份;已有的按外部 agent → 插件 → 定时请求 → 梦境补(`RouteEdits.completingSystem`),没缺的不写。改写前原样存 `routes.json.before-seed`;读不出或校验不过就不写、不记版本。
- 版本记录:某一步失败时,别的步骤照跑,做成了的逐个记在 `seed-version` 第二行起(「步骤名 版本」),下次只重来没做成的(第 1 批评审记的「删掉的被补回」由此解决)。全部成功时文件仍是一个整数。
- `RouteTableLoader` 只读一个文件,来源分四种:生效、沿用改坏前的、停用(启动时就是坏的)、不存在。没采用时不读 triggers.json,免得对着空表把它整份判成「接不住」。
- 决定 9 的写入与摘除本批做了(`RouteSync`):新的自定义身份(设置页新建或手放文件)自动写节点与路由,文件删掉的自动摘掉,改写前存 `routes.json.bak`。「新的」「删掉的」按 `~/.vela/routed-agents`(一行一个名字)认:记着的不再补,用户从表里删掉的路由不会写回来。手放的身份与原决定的「提示并一键补」不同,直接补,为的是手放身份照旧能派。
- 配置文件写错、没读进来的身份:节点照认、派不到,不让整张表停用。
- 决定 6 实现在 `RouteTable.targets`(`catchAllNode = "main"`)。
- 决定 10:设置「路由表」页(状态、问题、按节点列收哪些事件、补齐、清掉对不上的节点、打开文件)。
- 帮助正文的路由一节改写;示例仍是主干,不是出厂全表(正文 6500 字上限放不下)。

### 第 3 批(身份,2027-01-02)

- 留在代码里、运行时生效的身份只有 main 与外部 agent(claude-code、opencode,启动命令按 ADR-0072 不进配置)。`AgentProfileStore.resolve` 的参数改叫 `base`,只对这三个传;`Loaded.overridden` 删。
- 初始化版本升到 3(`HomeSeed+Identities.swift`,排在路由那一步之前):desktop.json 没有就写完整定义,有就把没写的字段用出厂值补全;rewrite.json 有就同样补全,没有而表里有 rewrite 节点就摘掉节点(改写前存 `routes.json.before-identities`)。改写身份文件前原样存到 `~/.vela/agents-before-seed/`,保留原权限;读不出或写错的不动,下次启动再试。main.json 与外部 agent 的文件不碰。desktop 模板直接用代码里的整段提示词,没做占位符。
- 设置页与插件指派对用户身份写完整定义;主 Agent、外部 agent 仍只记不同的。
- 身份清单:拿得到派活工具的干活 Agent,系统提示词多一段(`AgentRoster`),第一行是主 Agent。
- `dream` 进保留名;`agents/` 目录列不出时不摘路由。
- 帮助正文身份与路由两节改写(版本 3)。思考自测 M03 改成「自己打字替换或派给电脑操作」。
- ADR-0047 的两个键一并做了(`AgentModelChoice.swift`):引用按「供应商名/模型名」或唯一模型名认;认不出就退回全局,重载摘要与启动提示说原因;认得出但那个供应商没配好(没 key、地址非法)也退回全局,目前不提示。(两种退回 2027-01-02 都取消了,见 ADR-0047 修订。)老安装留下的 `rewrite` 身份,手机上照旧显示「改写」(决定 8 删掉的那一项补回)。带图请求:配的模型看不了图而看图选「同决策模型」时,图仍给全局决策模型。编辑弹窗加「模型」「思考强度」两个下拉。主 Agent 换了模型,顶栏窗口大小跟着换;会话记录里主 Agent 与干活 Agent 记各自的模型名。

### 第 4 批(定时的事由谁跑,2027-01-02)

- 定时项不另存字段,就是 `routes.json` 里的精确路由 `schedule.名字 → 身份`(`RouteEdits+Schedule.swift`)。指给主 Agent 就是不写。通用校验要求路由目标声明吃这类事件,所以接手的节点在 `consumes` 里补 `schedule.名字`,换走时一并摘掉。
- 定时表单(设置页与对话面板「定时」那一格是同一个)加「由谁跑」下拉,默认主 Agent;能选的是能派的干活 Agent,不含外部 agent。下拉没动过的保存不碰 `routes.json`;手写指给别处的(含外部 agent)照样列出来。
- 写入在重载队列上:先写路由(过不了校验整次不存),再写 `triggers.json`,后者写不成把路由退回去。
- 经应用删掉或改名的定时项(设置页、面板、主 Agent 的工具),它的精确路由一起摘掉。手改 `triggers.json` 删掉、改名的不跟着摘:两个文件都是用户在手改,应用不猜他改到哪一步。留下的旧路由也不让同名的新定时沿用:主 Agent 的工具新建一条同名的,先摘掉旧的精确路由,归主 Agent;设置页表单里新建的看得见下拉写着谁,照显示的来。
- 手写了几条同名精确路由的,下拉与定时工具把几个目标都写出来;下拉不动就都留着,改了就换成选的那一个。
- 主 Agent 的建定时工具不带这一项。帮助正文补一句(版本 4)。

### 评审遗留的修补(2027-01-02)

- 初始化或迁移没做完:启动后界面上提示原因(此前只进调试日志)。
- 路由表停用时启动:不补发「进程重启」的失败(留到表好了的那次启动,否则卡永远停在进行中);定时的运行记录不清;「Webhook 与定时」页写明为什么是空的。
- 定时或 Webhook 指给了配置没读进来的身份:提示这件事没人处理。不改投主 Agent(那等于把内容换一家模型)。
- 2027-01-02 评审遗留两处:定时的 `schedule_list` / `schedule_view` 写出由谁跑;直通的活还在做时,中途捎话叫起的那一轮不再提前推「做完了」。
