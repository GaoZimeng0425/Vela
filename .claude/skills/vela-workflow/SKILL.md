---
name: vela-workflow
description: Vela 的开发工作流:任务分级、组队、worktree 提交、测试、合并部署、推送、Android 构建。在本仓库改任何文件(代码、文档、配置)之前先加载。
---

# Vela 开发工作流

从 `AGENTS.md` 原文搬来(2026-12-23)。钩子的实现细节见 `docs/agents/develop-flow.md`。

## 任务分级

按下表分级执行。

| 级别 | 判定 | 做法 |
|---|---|---|
| 所有任务 | — | 开工前用 MCP `memory_search` 带任务关键词查记忆;完工后把非显而易见的结论用 MCP `memory_store` 写回(namespace `patterns`,key 用 `<领域>/<主题>`,`provenance_type: "agent_output"`)。纯问答且没有新结论的不写回 |
| 组队 | 新功能、改 3 个以上文件、跨模块重构、改模块公开接口、安全或性能相关;命中任一条即组队 | 照下面「组队:Ruflo 官方流程」走 |
| 小修 | 不命中组队条件:1–2 个文件的修改、文档、配置、问答 | 直接改,改完交一个评审代理(「每个改动都要评审」照旧) |

- **记忆只经 MCP 工具读写**。Ruflo 的记忆分两个文件:MCP 只读写 `.swarm/agentdb-memory.db`;CLI 的 `ruflo memory search` 只读 `.swarm/memory.db`,看不到 MCP 写的条目。两者的 `.swarm/` 都按进程当前目录定位,所以 **Claude Code 和 ZCode 一律在主检出启动**(子代理共用主会话的 MCP 进程,不受影响);在 `.worktree/<name>` 里启动的 Claude Code 会话会写进 worktree 自己的库,拆 worktree 时随之丢失。ZCode 的工具服务在启动命令里先挪到主检出(见 `ruflo-setup` 技能),记忆不分叉;但钩子照会话所在目录写 `.claude-flow/`,所以照旧在主检出启动。CLI 只用来排查,且回主检出跑;读 MCP 写的条目要加 `--path .swarm/agentdb-memory.db`。
- **构建与测试**:构建用 `swift build`、测试用 `swift test`(跑法见下「Git 流程」:只跑改动牵连到的,用 `git feat-test`)(不是 `npm run build && npm test`);代码与测试在 `Sources/` / `Tests/`(不是 `/src`、`/tests`);CLI 用 `ruflo …`(不是 `npx @claude-flow/cli@latest …`)。

## 组队:Ruflo 官方流程

来自上游 `ruvnet/ruflo` 3.88.1 的项目模板与向导(2026-12-23 核对)。**Ruflo 只记账、给建议、把关,活由 Claude Code 的代理干**:`swarm_init`、`agent_spawn`、`task_create` 只留记录,调用完立刻接着做事,不等它产出代码。

### 十二步

| 步 | 在 Vela 里怎么做 |
|---|---|
| 1 召回 | `memory_search` 查任务关键词,看相关 ADR;没查到就明说 |
| 2 勘察 | 读代码、依赖、当前状态,不知道的列出来 |
| 3 选路 | `guidance_brain({mode: "recommend", task: "…"})`,按下表选角色;挑够用的最小队伍 |
| 4 计划 | 写清验收标准、每个代理的文件范围、怎么验证;`task_create` 记账。碰到放行、密钥、外来内容、往外发东西的,**先**派 `security-architect` 看方案,把绕过的办法列成测试清单,再动手写 |
| 5 执行 | `git feat` 开 worktree,`swarm_init` 后按下面「派人」分批派出代理 |
| 6 测试 | 写的时候用 `swift test --filter` 盯相关的几组,含失败路径;`git feat-test` 那一套由 `git feat-done` 的门禁跑,跑的是同一套,不必先单独跑一遍 |
| 7 验证 | reviewer 对着具体提交号评审;涉及安全再加 `security-architect`。照下面「评审怎么收」 |
| 8 基准、9 优化 | 只在任务与性能有关时做:先量基线再改,没量过不说变快 |
| 10 凭据 | 汇报里写提交号、测试命令和结果;`memory_store` 存结论 |
| 11 交接 | 主会话收拢各代理的结果,写明没解决的;`hooks_post-task` 记结果,`swarm_shutdown` 收队 |
| 12 发布 | `git feat-done` 的门禁通过才合并,再推 develop;不动 `main` |

### 角色

| 任务 | 代理(按交接顺序) |
|---|---|
| 修 bug | `researcher` → `coder` → `tester` → `reviewer` |
| 新功能 | `researcher` → `system-architect` → `coder` → `tester` → `reviewer` |
| 重构 | `system-architect` → `coder` → `reviewer` |
| 性能 | `performance-engineer` → `coder` → `reviewer` |
| 安全 | `security-architect` → `coder` → `reviewer` |

和上游角色表不同的地方,都是有意的:

- 修 bug、性能两队加了 `reviewer`,因为每个改动都要评审。
- 安全队用 `coder` + `reviewer` 代替上游的 `auditor`:有人改,也有人审。
- 上游各队都有的 `coordinator` 由主会话担任,不另派。

选角色以这张表为准。`hooks_route` 和每条消息前自动冒出来的「Routing task」提示都是按关键词猜的(2026-12-23 实测:「加一个设置页」它以 95% 的把握推荐 `tester`),只当参考。

### 派人

- `swarm_init({topology: "hierarchical", maxAgents: 8, strategy: "specialized"})`。
- 用 `Agent` 派人,都给 `name`,后台运行;提示里写清任务、worktree、文件范围、结论写在最后的回复里(会自动送到主会话,不再用 `SendMessage` 发一遍同样的);并写明「先读 `AGENTS.md` 和 `vela-workflow`,与你自带的说明冲突时以它们为准」——`security-architect`、`performance-engineer` 等角色自带的说明还在教用 `npx` 读写记忆。
- 互不依赖的(多路调研、互不重叠的模块)在同一条消息里一起派。有先后的,等上一位交接后再派下一位,把上一位的结论写进提示。(上游是一次全派出去,后面的各自等消息;这里改成分批,省掉干等的代理。)
- 派完接着做不冲突的事,不轮询。
- 同一时刻一个 worktree 只有一个写入者;并行写代码就各开一个 `git feat` worktree。`coder` 与 `tester` 先后接力时共用一个(上游要求每个写入代理各占一个,这里有意放宽:交接后前一位不再写)。只读调研可以并行。
- 公共清单、锁文件、重叠改动只由主会话合并。
- 子代理不能自己扩大工具、网络、密钥、花费或并发的范围。

### 评审怎么收

2026-12-28 加。联网功能 48 分钟写完,又过了 4 个小时才合并:评审三轮、返工三轮,一半以上的时间有命令在排队。

- **只有「必须修」拦合并**:丢数据、泄露、崩溃、主要用法不能用,这几类要有跑过的复现;越权(绕过审批就执行、读写到不该碰的地方、没经同意往外发、外来内容指挥 agent 做事),有跑过的复现,或能照代码一步步讲清怎么绕过去,都算。其余的记进 ADR 的「没做的」或 `docs/roadmap.md`,合并后再说。
- **最多两轮**:第一轮全看;第二轮由提出的那位核「必须修」的那几条,以及为修它们改出来的差异。第二轮还有「必须修」,不再往原来的规则上打补丁,退回更简单、更保守的做法(比如「一律问」);退回的差异仍交那位核一次,没有「必须修」才合。
- **评审通过就合**,主会话不再顺手加改动。门禁没过而改了代码,这部分差异交原评审核过再合,不算新一轮。
- **两小时线**:从动手写算起两小时还没合并,停下来砍到能用的最小版,剩下的另开分支;砍完的版本照样要评审过、没有「必须修」才合;汇报里写明砍了什么。
- **先合最小能用的**:同类的东西有好几个(几家服务、几种来源)时,先做一个走通、合并,其余的再加。

### 少排队

- 一批修改,提交前正常只跑两次测试:会红的测试一起写、跑一次看红;全改完再跑一次看绿,没过就修完再跑。不一条一跑。
- 评审不重跑实现方跑过的测试,只为拿不准的猜想跑探针。
- 与本次无关的偶发失败:单独重跑一次,过了就记下来另修,不反复跑。

## Git 流程

搬自 NemoNotch(2026-10-22),细节与逃生口见 `.githooks/` 各文件头注释与 `docs/agents/develop-flow.md`。**Agent 改完代码不要在主检出直接 commit —— pre-commit 会拦。**

- 主检出常驻 `develop`,只接收合并;所有提交发生在 feature worktree:`git feat <name>` 开工(自动装依赖;失败按提示重跑 `worktree-setup.sh`)→ `cd .worktree/<name>` 开发提交 → 回主检出 `git feat-done <name>` 收尾(要求 worktree 干净 → lint 与格式检查(Swift、Kotlin)→ 测试门禁 → 合并 → 清理依赖与产物、拆 worktree → 推送)。
- **做完推送**(2026-12-19 用户定,不用问):`git feat-done` 合并完自动 `git push origin develop`,只推 develop、不动 `main`;它会先列出要推的提交——别的会话会并行往 develop 合并,推的是当时 develop 上的全部,数字和先前汇报对不上就照实写明多出来的是谁的。没推成(落后、超时、被拒)按输出的提示处理。
- **测试怎么跑**(2026-12-24 用户定:「每次改动都只测试这条链路上的」):写代码时和合并时都只跑改动牵连到的。Swift 在 worktree 里跑 `git feat-test`:先编译,再按编译器的索引从改动的函数沿「谁用到它」一路找到测试,只跑这些;`--list` 只看会跑哪些,`--all` 全部跑。只想盯一条测试时照旧 `swift test --filter`。Android 在 `android/` 下用 `./gradlew :app:testDebugUnitTest --tests <类或方法>`,门禁里动了 `android/` 仍跑全部。
- **重活全机排队**(`.githooks/queue.pl`):`swift build` / `swift test`、gradle、`git feat-test`、`git feat-done` 按到达顺序一次跑一个;`git feat-done` 整个收尾只排一次、占到结束。只问版本与路径的、只查 Kotlin 排版的、`swift run` / `swift package` 不排。Claude Code 会话开始时钩子把 `.githooks/queue-bin/` 放到 PATH 最前,照常敲就行;ZCode 里敲 `git queue swift …`。`git queue` 不带参数看在跑、排队、最近跑完的(流水在 git 公共目录的 `vela-queue/log`)。排队最多 `VELA_QUEUE_LIMIT` 秒(默认 3600,到点退出 75);轮到后最多 `VELA_QUEUE_RUN_LIMIT` 秒(默认 2700,`git feat-test` 7200、`git feat-done` 10800,到点 124)。停掉重来,600 秒内同一工作树回到原位。同时跑几个改 `git config vela.queueSlots`(默认 1);应急不排 `VELA_SKIP_QUEUE=1`。
- **`git feat-test` 什么时候会自己改成全部跑**:动了 `Package.swift`、`Package.resolved`,编译索引缺失或比源码旧,找不到 Xcode 里要用的零件;它会说明原因。规则、看不出来的几种怎么处理,见 `.githooks/affected-tests.py` 文件头。新写「直接读仓库里文件」的测试时(用 `#filePath` 定位仓库),在那一行末尾写 `// feat-test 读:目录/`,否则它每次都跑。要全量把关时 `VELA_FULL_TESTS=1 git feat-done <name>`。
- 合并进 develop 触发 `post-merge` 钩子自动 `scripts/build-app.sh`(构建 + 苹果开发证书签名 + 装 /Applications + 重启)。干跑验证:`VELA_HOOK_DEBUG=1`;跳过测试门禁:`VELA_SKIP_TESTS=1`(Swift 与 gradle 两项都跳过);带未提交改动收尾:`VELA_ALLOW_DIRTY=1`;不推送:`VELA_SKIP_PUSH=1`;跳过 lint 与格式检查:`VELA_SKIP_LINT=1`(pre-commit 也查暂存的 `.swift`,规则见 `.swiftlint.yml`、`.swiftformat`;暂存的 Kotlin 用 Spotless 查;格式不过时跑提示的修复命令再 `git add`)。
- **门禁与部署按改动路径分流**(ADR-0036 第 5 节,判断在 `.githooks/change-plan.sh`):`git feat-done` 看分支相对 develop 改了哪些路径(改名按「删旧 + 加新」两条算)。Swift 测试反着判:只有确定无关的路径不跑——`docs/`、`.claude/`、`.claude-flow/`、`.githooks/`、`.kit/`、`research/`、`spikes/`、`.mcp.json`、`CAPABILITIES.md`、除根目录 `DESIGN.md` 外各处的 `*.md`,以及 `android/` 下的改动;其余一切(含 `DESIGN.md`、`Package.resolved`、`Tests/`、`Resources/`、`scripts/`)都跑。动了 `android/` 在 worktree 的 `android/` 下跑 `./gradlew :app:testDebugUnitTest`;`proto/` 与 Android 的令牌文件 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(检查它的测试在 `swift test` 里)两项都跑。分支里没有 `android/gradlew` 时:develop 上已有就中止,提示先把 develop 合进分支;两边都没有才跳过 gradle 并说明。两项都要跑时先 Swift 后 gradle,任一失败即中止;一项都不用跑就跳过门禁。`post-merge` 看这次合并带进来的改动(合并提交相对第一父提交):全在 `android/` 下就不跑 `scripts/build-app.sh`,只打印一行提示,其余照旧构建部署。
- **Android 端**:gradle 构建要 `JAVA_HOME=/opt/homebrew/opt/openjdk@17`、`ANDROID_HOME=$HOME/Library/Android/sdk`(门禁对已设的不覆盖,没设的补上)。Android 不自动装机:`./gradlew :app:assembleDebug` 后 `adb install -r app/build/outputs/apk/debug/app-debug.apk`。截图测试(roborazzi)在 `testDebugUnitTest` 里默认是校验模式,和基线 png 对不上就红;界面有意改了才重录——删掉对应的旧 png,跑 `./gradlew :app:recordRoborazziDebug`,新基线随改动一起提交。
- `main` 是发布快照分支,只接收 develop 的合并(`git checkout main && git merge --no-ff develop`),不直提。
- 改了 `.githooks/` 下任何文件后必须重跑 `sh .githooks/install.sh`(钩子自检会兜底,但会中止当次命令)。
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree。
- Ruflo swarm 的 worktree 隔离与此流程契合:子代理在各自 worktree 工作,最终仍经 `git feat-done` 合并进 develop。
