# Vela

macOS 原生语音 agent 应用(Swift / SwiftPM),Android 端在 `android/`(Kotlin + Compose)。代码在 `Sources/` 与 `Tests/`,构建部署脚本是 `scripts/build-app.sh`。本文件是 Claude Code 和 ZCode 共用的唯一一份项目规矩,读完就知道在这个仓库里怎么干活;具体命令的敲法在技能里,用到再读。不要新建 `CLAUDE.md`:Claude Code 有了它就不再读本文件。

## 开发流程

**开工**

1. 会话一直开在主检出。`git feat <name>` 开一个工作树,进去(`cd .worktree/<name>`)改;怎么提交、合并见技能 `vela-workflow`。不要在 `.worktree/` 里启动新的会话(派子代理不算,它们共用当前会话):Ruflo 的记忆库按会话所在目录找,会在别处另建一份。
2. 调三个 Ruflo 工具(Ruflo 是本仓库装的协调工具):查记忆 `memory_search`(namespace `patterns`)、路由 `hooks_route`(任务描述写成英文,它只认英文)、登记 `hooks_pre-task`(`taskId` 用分支名,再给一句描述)。Ruflo 只负责记录和建议,活由你自己接着干,不等它产出。
3. 读懂相关代码再动手。除了改错字、一两行的明显修复,技术方案没想清楚不写代码。

**做事**

- 规则:只做被要求的事,不多不少。非必要不新建文件,先改现有的;没被明确要求不新建文档。新文件不放仓库根目录:代码进 `Sources/`、测试进 `Tests/`、文档进 `docs/`、脚本进 `scripts/`。改之前先读文件;数据进来的地方要校验。不提交密钥、凭据和 `.env`。单个文件不超过 500 行。提交信息不加 `Co-Authored-By`。
- 谁来做:默认你自己从头做到尾。只有大改才组队——新模块、给 agent 加新能力、改模块的公开接口、跨模块重构、动审批 / 权限 / 沙箱、让 agent 能往外部发东西、改数据的存取格式。`hooks_route` 建议组队不算数,以这条清单为准。组队时每个写的代理一个工作树、各管各的文件;只读调研可以并行;`Package.swift`、`Package.resolved` 这类共用的文件只由主会话改;子代理的权限只能比主会话少,不能自己加工具、网络、密钥、花费、并发。
- 写或改代码照技能 `ub-mode` 的次序:先做成、再做对、再照惯例;函数写小而单一、不重复、测得到行为;它说先写测试,按下面「测试」来。
- 测试写最小的。修 bug 先写一条会红的行为测试,再改代码。新能力先做出来,做完看要不要补一条核心测试——想不出「没有它,哪种用户看得出的坏情况会漏」就不补。界面、文案、样式不写测试,只修被这次改动弄红的。不为测试另起测试设施。
- 跑测试按次算:写的时候不跑。一批改完先把 diff 读一遍、类型和名字对一遍,再跑自己写或改的那几条(修 bug 见红、见绿各一次);合并时 `git feat-done` 再跑一次。红了修完当然要再跑,不算破例——省次数靠的是每次跑之前先读报错、把能自查的都查完,别带着猜一遍遍跑。
- 评审:大改派一个评审代理、只一轮,只有「必须修」(丢数据、泄露、崩溃、主要用法不能用、越权)拦合并;合并时的检查红了,修掉直接合,不交回评审;其余建议记进 `docs/ideas/open-items.md`。其余改动自己把完整 diff 读一遍就算评审。
- 给 agent 核心加能力前,先对照 DSH(DeepSeek Harness,另一个开源的 agent 实现,本机在 `~/Learn/agents/coding-agents/deepseek-harness`);核心指循环、工具、审批与权限、沙箱、会话、上下文、子智能体、skill、MCP、插件、钩子、定时、系统提示词、模型调用。先看它的 `docs/subsystems/README.zh.md` 找到对应那篇,再读 `packages/` 源码;动手前把方案写在给用户的回复里(不另建文件,不用等他回复),写明它怎么做、Vela 现在怎么做、照搬哪些、哪里有意不同和为什么、有没有更简单的现成做法、大概多少代码,它没有的写一句。Android 端与界面、录音、语音不用对照;两头都沾的拆开判。
- 从动手写第一行代码算起(排队等待也算)一小时还没合并:砍到能用的最小版先合,砍的是范围、不是方案;剩下的另开分支。

**这个仓库的地形**

- 编译、测试、合并这类重活全机排队,CPU 忙时一次跑一个、闲时最多三个一起跑:`swift` 命令、`git feat-test`(只跑改动牵连到的测试)、`git feat-done` 都会自己排队;在 ZCode 里直接敲 `swift` 要在前面加 `git queue`。排队靠的是命令外面的一层包装,所以别套 `timeout`、别写 `/usr/bin/swift` 这样的绝对路径、别用 `xcrun swift` 或登录 shell(比如 `zsh -l`),这些都会绕过它。
- 临时文件一律放你所在那份检出(主检出,或 `.worktree/<name>`)的 `.build/tmp/`。Swift 测试用测试代码里自带的 `TestTempRoot.url`;测试里建设置存储时,存储的名字用 `TestTempRoot.suiteName`。改 `.githooks/` 下的脚本时用它自带的 `vela_mktemp`。
- 改 `proto/` 要在同一个提交里把 Mac、Android 两端一起改,并跑 `scripts/gen-proto.sh` 重新生成 `Sources/RemoteBridgeProto/`(生成物不手改)。
- 仓库根目录的 `.kit/` 是从 `~/Learn/mine/macos-playbook/kit` 同步来的副本(在那边跑 `kit.sh sync` 更新),不在本仓手改;签名和密钥检查都在里面,不自己调 `codesign`,不换证书。

**收尾**

1. 回到主检出目录跑 `git feat-done <name>`:它查代码排版和格式、跑改动牵连到的测试,过了才合并进 develop;没过就修完重跑。合并会自动构建、重启 Vela 并推送 develop。`main` 只收 develop 的合并,不直接往上提交。
2. 登记结果 `hooks_post-task`(成没成、学到的模式如实填),写回 `memory_store`(namespace `patterns`,只写不显而易见的结论)。
3. 向用户汇报,怎么写见下面「和用户打交道」。

## 和用户打交道

- **不问,做完汇报**:做事途中不向用户提问、不弹选项、不以「要你定」收尾;要不要问用户,拿不准时按推荐做法先做(挑代价小、撤得回的),汇报里写明。他自己问的照答;他说「先对齐需求」「先不动手」「这个我来定」的,等他的一句话。用户只说人话提事,不碰 git。
- **不问也不做的**:撤不回的,或越出这个仓库和上面这套流程的事——删数据、拿用户的密钥发请求、替他对外发消息——汇报里留给他。
- **汇报怎么写**:回答问题或汇报一个决定时,先用两三句说清涉及的机制;替用户做了决定就给「现状 → 改后」对照(大改动用表),写清别的做法和代价;把新信息和结论分开,没数据就列缺口,被问「确定吗」先自核再答;用户要看代码就把代码贴进对话,链接只作导航。
- **说人话**:用功能名和大白话,不用工单编号、代号、内部缩写;命令名、工具名照原样写,别硬译成别的词。
- **起名**:要起的名字按用户的口味:不用拼音,不用和已有名字意思重叠的词(比如已经有了「提醒」,就别再起「提示」);起的名字在汇报里列出来给他过目。
- **先读规范再推惯例**:往既有系统放内容前先找权威规范文件,不从目录名和先例反推。
- **设计口味**:两个东西抢同一个资源,先看能不能从结构上让它俩不用抢,消除不掉才加锁;某一类成员要走特殊通道,说明层次切错了,重切层次而不是打补丁。
- 中文交流;代码注释与标识符随代码库惯例。

## 目录

| 要做什么 | 去哪看 |
|---|---|
| 改任何文件:开工、提交、跑测试、合并、推送、Android 构建 | 技能 `vela-workflow` |
| 记想法、脑暴、把想法写成 ADR、问还有什么没做 | 技能 `vela-ideas`;没定案的都在 `docs/ideas/` |
| 写代码、改代码 | 技能 `ub-mode` |
| 改界面 | 技能 `vela-ui` 与 `DESIGN.md`;Mac 界面再加 `apple-hig`,与 `DESIGN.md` 冲突时以它为准;各界面说明在 `docs/design/` |
| 写 Mac 端代码 | 窗口、菜单、权限、录屏、AppKit、签名公证看 `axiom-macos`;SwiftUI 看 `swiftui-specialist`、`swiftui-whats-new-27`;卡顿、占用高看 `xctrace` |
| 写 Android 端代码 | Kotlin 看 `kotlin-concurrency-and-flow`、`kotlin-control-flow`、`kotlin-api-design`;Compose 看 `compose-state-and-effects`、`compose-component-design`、`compose-animations`、`compose-ui-testing-patterns`、`jetpack-compose-performance` |
| 换机器、升级 Ruflo、工具或钩子出问题 | 技能 `ruflo-setup` |
| 领域词汇、架构决策、调研笔记 | `CONTEXT.md`、`docs/adr/`、`docs/research/` |

技能按名字加载;加载不了就读 `.claude/skills/<名字>/SKILL.md`(两个环境读的是同一批文件)。第三方技能与本文件冲突时以本文件为准。
