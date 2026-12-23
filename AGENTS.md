# Vela

macOS 原生语音 agent 应用(Swift / SwiftPM)。产品代码在 `Sources/`(22 个库 + 1 个可执行)与 `Tests/`;构建部署脚本在 `scripts/`(`scripts/build-app.sh` = 构建 + VelaDev 签名 + 装 /Applications + 重启);领域上下文见 `CONTEXT.md`,架构决策见 `docs/adr/`,界面风格见仓库根的 `DESIGN.md`,调研笔记在 `docs/research/`。Android 端「Vela」在 `android/`(Kotlin + Compose,包名 `com.gaozimeng.vela.android`),两端共用的契约在 `proto/`:改 `proto/` 要在同一个提交里把两端一起改(ADR-0036)。Mac 端的生成代码在 `Sources/RemoteBridgeProto/`,不手改:改完 `proto/` 跑 `scripts/gen-proto.sh` 重新生成,漏了的话契约对账测试会红。

本文件是两个宿主共用的协作规则:ZCode 直接读它;Claude Code 经 `CLAUDE.md` 顶部的 `@AGENTS.md` 引入。产品代码不因开发流程变化而改动。

## 开发流程:Ruflo(2026-10-25 起)

开发流程由 Ruflo 承担:Claude Code 里是完整的;ZCode 里从 2026-12-19 起接它的 Agent 编排与流程(工具服务、流程规则、ZCode 认得的钩子、技能),插件和另外三种钩子不接。

- **Claude Code**:按 `CLAUDE.md`(Ruflo 生成的协调协议)工作。hooks、89 个 agent、31 个 skill、命令组,以及 SPARC / DDD / ADR / 测试生成 / 安全审计 / 文档 / 成本追踪 / AgentDB 记忆 / swarm / mods / console 共 11 个插件,都在 `.claude/` 与 `.claude/settings.json`(项目作用域,首次可信启动时自动从 `ruvnet/ruflo` 市场安装)。MCP server 由项目级 `.mcp.json` 注册,直接启动 bun 全局装的 `${HOME}/.bun/bin/ruflo mcp start`,与 CLI 同一份、同一版本;2026-11-02 起跟随最新版(此前锁定 3.63.6):用户的每日更新脚本 `bun update -g` 连带升级 ruflo,版本只在 bun 全局安装处定,`.mcp.json` 不写版本。2026-10-28 前用 `npx -y ruflo@<ver>`:换版本后首次启动要现下载整套依赖(实测 7 分钟),超过 Claude Code 的 30 秒连接超时;缓存后仍要约 10 秒,bun 直启 1–2 秒。MCP 没有退回 `npx` 的后备:没装 bun 全局版时直接起不来,新机器先 `bun add -g ruflo`。
- **ZCode**:接 Ruflo 的 Agent 编排与流程(2026-12-19 用户定「接不全就只接这两样」)。工作区级 `.zcode/config.json` 注册同一个 MCP server(经启动脚本 `.zcode/ruflo-mcp.sh` 起同一条 `ruflo mcp start`,派活、组队、路由、记忆库的工具都在里面;ZCode 没有不自动启动的开关,每个会话都会起一份,所以脚本里先挪到仓库主目录再起——Ruflo 的记忆库按进程所在目录找,不挪的话开在工作树里的会话会把记忆写进工作树自己的库),并把 `.claude/settings.json` 里 ZCode 认的 5 种钩子事件照搬过来(会话开始、提交提示、Bash 调用前、写文件后、停下;ZCode 只支持 7 种事件,压缩前 / 会话结束 / 子代理结束挂不上。时限:Claude 那边 `timeout` 的单位是秒,里面写的 15000、10000、5000 等于没上限;ZCode 只收毫秒,这边同一个数当毫秒用、不足 1000 的按秒换,上限落到 5–30 秒。钩子自己出错不拦操作,超时也放行;Bash 调用前那个钩子是道闸门,危险命令靠退出码 2 照常拦,它读不到命令、看不懂输入或自己跑超时时也按拦处理);工作区钩子要用户本人在 ZCode 里信任一次才挂(2026-12-19 实测:新会话启动时出审阅卡,或 `zcode hooks trust grant --workspace <仓库> --all-current --bundle-digest <摘要>`;钩子命令一改就要重审,`zcode hooks trust status` 看现状);工具服务在会话启动时连接,改了这两处配置都要新开会话才生效,技能不用(合并后当场出现在正在跑的会话里);`.zcode/skills` 链到 `.claude/skills`。ZCode 起钩子的 PATH 里没有 `~/.bun/bin`、npm 全局目录里也没装 Ruflo 时,`.claude/helpers/hook-handler.cjs` 找不到 CLI,会退到不锁版本的 `npx` 拉 npm 上的最新版,它一启动就把主检出的 helpers 改成那一版,仓库的 helper 于是跟着 npm 最新版走(2026-12-22 新机器实测)。补法是在 `~/.npm-global/lib/node_modules/` 下放 `ruflo` 与 `@claude-flow/cli` 两条链接,指向 `~/.bun/install/global/node_modules/` 下的同名包(查找顺序的最后一步;不在仓库里,换机器要重放)。验证:PATH 里去掉 `~/.bun/bin` 后调 `hook-handler.cjs` 导出的 `resolveCliBinForHook()`,返回 `~/.npm-global/…/cli/bin/cli.js` 才算成。11 个插件、状态栏不接。工具服务的启动写在脚本文件里:`.zcode/config.json` 只留 `/bin/sh` 加 `.zcode/ruflo-mcp.sh` 这一个不含空格的参数。2026-12-22 新机器上两次看到这个文件在会话启动后被改写——含空格的启动参数被按空格拆成多段,服务被加上 `"enabled": false`(谁触发的没抓到,推断是 ZCode 存回配置);拆开的写法立刻退出,之后新开的会话里 Ruflo 的工具全部缺席。发现 `git diff -- .zcode/config.json` 里有这种改写,就 `git checkout -- .zcode/config.json` 恢复,再新开会话。PATH 上没有 `node` 时脚本退回 ZCode 自带的 node。脚本路径相对会话所在目录:在仓库的子目录里开会话会找不到它,那个会话就没有 Ruflo 的工具(之前把脚本写在配置里的老写法不受这个限制)。配置和脚本在同一棵树里一起走,少了脚本对账测试会红。两边各写一份的接线由 `Tests/VelaTests/ZcodeRufloWiringTests` 逐条对账:改了 `.mcp.json` 或 `.claude/settings.json` 里的钩子,这边要跟着改。`CLAUDE.md` 是流程规则本身,ZCode 不自动读它:ZCode 里做流程性工作(规格 → 架构 → 实现 → 测试 → 评审)前先读 `CLAUDE.md`,和下面的任务分级一起照着走,角色由 ZCode 自己的子代理担;Ruflo 的工具用 ToolSearch 找(常用 `memory_search`、`memory_store`、`hooks_route`、`swarm_init`、`agent_spawn`)。ZCode 里做开发任务(写代码、改代码、查技术方案)开工先加载 `ub-mode` 技能(2026-12-19 用户定)。
- **需求进入方式不变**:用户只说人话提事;agent 负责路由与落地,用户不碰 git。
- **CLI 用 bun 全局安装**:`bun add -g ruflo`(新机器首装;之后由每日更新脚本升级)。依赖的安装脚本(better-sqlite3 等原生模块)靠 `~/.bun/install/global/package.json` 的 `trustedDependencies` 放行,已列好 `@claude-flow/cli`、`agentdb`、`agentic-flow`、`better-sqlite3`、`argon2`、`hnswlib-node`、`onnxruntime-node`、`protobufjs`、`@google/genai`、`sharp`、`tldjs`。新机器上装完先 `bun pm -g untrusted` 看列出了哪些,清单里的用 `bun pm -g trust <包名…>` 放行,再确认清单里的都已放行;清单外列出的不属于这份清单(2026-12-22 新机器首装 3.88.0:被拦的是清单里的前 9 个,`sharp`、`tldjs` 没被拦;清单外的 `@anthropic-ai/claude-code`、`esbuild`、`@deepseek-ai/dsh-subprocess-local`、`koffi`、`node-pty`、`core-js` 是这台机器别的全局包带进来的)。bun 的全局目录不随 fnm 切换的 Node 版本走(2026-10-27 从 npm 换来,起因:默认 Node 换版本后 npm 全局那份找不到,钩子悄悄退回不锁版本的 `npx`);但 better-sqlite3 等原生模块按安装时的 Node 现场编译、只认那个 ABI——钩子用 Claude Code 自己的 node 跑 CLI,换 Node 大版本(如 fnm 切到 v26)后命令能启动但读写记忆会失败,必须重装。ZCode 那边的工具服务和钩子跑在 ZCode 自带的 node(2026-12-19 是 v24.21.0)上,不跟 fnm 走:那样重装之后 Claude Code 这边好了,ZCode 这边可能仍读写记忆失败(推断,没实测过)。2026-12-22 新机器实测:ZCode 自带的 node 是 v22.16.0(abi 127),PATH 上是 v24.24.0(abi 137),清单里的五个原生模块(`better-sqlite3`、`hnswlib-node`、`argon2`、`onnxruntime-node`、`sharp`)在两边都能加载(原因没查,推断是走了跨 ABI 的预编译包),上面那条担心在这五个身上没出现。`.claude/helpers/` 的钩子先查 npm 全局前缀,再经 PATH 上 `~/.bun/bin/ruflo` 的符号链接找到这份;都没有时退回不锁版本的 `npx`。状态栏脚本不探测 bun 全局目录:依次试 `~/.claude/plugins/marketplaces/ruflo` 里的 CLI、项目内与 npm 全局的安装,最后退回 `npx --prefer-offline @claude-flow/cli`;这些副本的版本可能与 bun 全局不同(只影响显示,但较新的副本启动时也会刷新 helpers)。手动调 CLI 一律用 `ruflo …`,不照 `CLAUDE.md` 示例里的 `npx …@latest`。
- **Ruflo 的 Claude 配置只放项目级**:钩子、插件、MCP、状态栏都在本仓库 `.claude/` 与 `.mcp.json`,不进 `~/.claude/`——其他项目用别的工作流。`ruflo init` 曾往全局 `~/.claude/CLAUDE.md` 写入下面这段,已移到这里:
  - 多文件任务或复杂功能时,用 ToolSearch 找并调用 Ruflo 的 MCP 工具;常用 `memory_store`、`memory_search`、`hooks_route`、`swarm_init`、`agent_spawn`。
  - 开工前看 system-reminder 里的 `[INTELLIGENCE]` 模式建议。
- **跟随升级:helpers 同步**:仓库里提交的 `.claude/helpers/` 中 6 个关键 helper(`hook-handler.cjs`、`statusline.cjs`、`router.cjs`、`learning-loop.cjs` 等,以包内 `helper-refresh` 的 `CRITICAL_HELPERS` 为准)连同 `helpers.manifest.json`、`.helpers-version`,会在新版 CLI 第一次于某目录启动时被自刷新改写成包内版本——在主检出发生就弄脏 develop。每日更新脚本在 `bun update -g` 之后调用 `scripts/sync-ruflo-helpers.sh`:版本没变直接退出;变了就在 `feature/ruflo-<ver>` worktree 里触发同一个自刷新并提交,还原主检出里内容相同的改动,再 `git feat-done` 合并(带 `VELA_HOOK_DEBUG=1` 跳过自动构建,helpers 不进 Vela.app)。脚本先做前置检查,不满足就退出码 2 跳过、什么都不创建,下次再试:主检出不在 develop、正处在合并/变基中途、helpers 以外有已跟踪的在途改动(否则 `feat-done` 会替在场会话 stash/pop)。全局版本不高于已提交版本时退出码 1 报错(自刷新只向前,不降级)。提交后、合并前失败可直接重跑(复用同版本的分支与 worktree);其余失败按报错提示手动清理 `.worktree/ruflo-<ver>` 与分支——重跑前又出了新版本时旧的那个不会自动清。清理残留:先 `git worktree remove --force .worktree/ruflo-<ver>`,再 `git feat-gc`(已合并)或 `git branch -D feature/ruflo-<ver>`(未合并)——`git feat-gc` 跳过仍有 worktree 的分支、不删未合并分支,单跑它清不掉。
- **手动升级 / 跑 `ruflo init upgrade` 时**:在 feature worktree 里跑;升级后检查 `CLAUDE.md` 顶部的 `@AGENTS.md` 仍在、`~/.claude/` 没被写入 Ruflo 内容,并把 `.claude/helpers/` 逐个与包内自带的 `~/.bun/install/global/node_modules/@claude-flow/cli/.claude/helpers/` 比对——3.63.6 的 `init upgrade` 会用 CLI 内置生成器强制重写 `session.cjs`、`memory.cjs`,而生成器没跟上包内副本:`session.cjs` 丢掉会话文件损坏自愈与 `get` 命令(`memory.cjs` 仅注释不同),以包内版本为准。`statusline.cjs` 等 6 个关键 helper 必须与包内原样一致:CLI 每次启动按包内签名清单校验,不一致就换回包内版本(`init upgrade` 本身也会把 `statusline.cjs` 改写成写死本机路径的版本,升级后同样要换回包内原版)。不要跑 `ruflo init --force`:它会补回包内全部 helper,包括已删的 `setup-mcp.sh`(以 local 作用域注册不锁版本的同名 `claude-flow`,遮蔽 `.mcp.json`)。发现主检出 helpers 无故漂移,先自检 `ruflo --version` 的版本号是否等于已提交的 `.claude/helpers/.helpers-version`;不等就是还没同步,跑一次 `scripts/sync-ruflo-helpers.sh`。
- **运行时数据已 gitignore**:`.claude-flow/data|logs|sessions/`、`.swarm/`、仓库根的 `ruvector.db`、`.claude/settings.local.json`,以及 3.63.6 起 CLI 运行时生成的策略状态(`.claude-flow/policy/`、`.claude-flow/harness-active-policy.json`、`.claude-flow/mods/session.json`、`.claude/proven-config.json`、`.claude/.proven-config-version`),还有插件运行时状态(`.claude-flow/*-mod/`、`.claude-flow/cost/`)与 SwiftPM 本机配置(`.swiftpm/`)。随仓库提交的是 `CLAUDE.md`、`.mcp.json`、`.claude/`、`.claude-flow/config.yaml` 与 `CAPABILITIES.md`。
- 不接 Ruflo 的云端服务(flow-nexus / ruOS / Managed Agents);相关 skill 已移除,本地能力足够。

### 任务分级(2026-10-28 定)

按 `CLAUDE.md` 的「When to Swarm」分级执行,不是每个任务都跑满 12 步;判定标准以下表为准(与模板不同处已调整)。

| 级别 | 判定 | 做法 |
|---|---|---|
| 所有任务 | — | 开工前用 MCP `memory_search` 带任务关键词查记忆;完工后把非显而易见的结论用 MCP `memory_store` 写回(namespace `patterns`,key 用 `<领域>/<主题>`,`provenance_type: "agent_output"`)。纯问答且没有新结论的不写回 |
| 组队 | 新功能、改 3 个以上文件、跨模块重构、改模块公开接口、安全或性能相关;命中任一条即组队 | 架构 → 编码 → 测试 → 评审流水线(角色见 `CLAUDE.md` 的 Agent Routing);写代码的代理各占一个 `git feat` worktree、文件范围不重叠;最后由主会话经 `git feat-done` 合并 |
| 小修 | 不命中组队条件:1–2 个文件的修改、文档、配置、问答 | 直接改,改完交一个评审代理(「每个改动都要评审」照旧) |

- **记忆只经 MCP 工具读写**。Ruflo 的记忆分两个文件:MCP 只读写 `.swarm/agentdb-memory.db`;CLI 的 `ruflo memory search` 只读 `.swarm/memory.db`,看不到 MCP 写的条目。两者的 `.swarm/` 都按进程当前目录定位,所以 **Claude Code 和 ZCode 一律在主检出启动**(子代理共用主会话的 MCP 进程,不受影响);在 `.worktree/<name>` 里启动的 Claude Code 会话会写进 worktree 自己的库,拆 worktree 时随之丢失。ZCode 的工具服务在启动命令里先挪到主检出(见上),记忆不分叉;但钩子照会话所在目录写 `.claude-flow/`,所以照旧在主检出启动。CLI 只用来排查,且回主检出跑;读 MCP 写的条目要加 `--path .swarm/agentdb-memory.db`。
- **`CLAUDE.md` 是 Ruflo 的通用模板,与本仓库不符处以这里为准**:构建用 `swift build`、测试用 `swift test`(跑法见下「Git 流程」:编码期间只跑本功能的最小测试,全量只由门禁跑)(不是 `npm run build && npm test`);代码与测试在 `Sources/` / `Tests/`(不是 `/src`、`/tests`);CLI 用 `ruflo …`(不是 `npx @claude-flow/cli@latest …`)。

## Git 流程:develop 集成 + worktree 功能流(合并即部署)

搬自 NemoNotch(2026-10-22),细节与逃生口见 `.githooks/` 各文件头注释与 `docs/agents/develop-flow.md`。**Agent 改完代码不要在主检出直接 commit —— pre-commit 会拦。**

- 主检出常驻 `develop`,只接收合并;所有提交发生在 feature worktree:`git feat <name>` 开工 → `cd .worktree/<name>` 开发提交 → 回主检出 `git feat-done <name>` 收尾(测试门禁 → 合并 → 拆 worktree)。
- **做完推送**(2026-12-19 用户定,不用问):`git feat-done` 合并完就 `git push origin develop`,只推 develop、不动 `main`。推之前在同一句命令里重数一遍领先几笔(`git fetch origin develop && git rev-list --count origin/develop..develop`,数完再推)——别的会话会并行往 develop 合并,推的是当时 develop 上的全部;数字和先前汇报里的对不上,照实写明多出来的是谁的。
- **测试怎么跑**(2026-12-16 用户定):编码期间只允许跑最小测试——正在写的这一条功能自己的测试,Swift 用 `swift test --filter` 定位到它,Android 在 `android/` 下用 `./gradlew :app:testDebugUnitTest --tests <类或方法>`;门禁测试(全量 `swift test`、全量 `:app:testDebugUnitTest`)只能由 git hook 触发,也就是 `git feat-done` 的测试门禁,不许自行跑。
- 合并进 develop 触发 `post-merge` 钩子自动 `scripts/build-app.sh`(构建 + VelaDev 签名 + 装 /Applications + 重启)。干跑验证:`VELA_HOOK_DEBUG=1`;跳过测试门禁:`VELA_SKIP_TESTS=1`(Swift 与 gradle 两项都跳过)。
- **门禁与部署按改动路径分流**(ADR-0036 第 5 节,判断在 `.githooks/change-plan.sh`):`git feat-done` 看分支相对 develop 改了哪些路径(改名按「删旧 + 加新」两条算)。`swift test` 反着判:只有确定无关的路径不跑——`docs/`、`.claude/`、`.claude-flow/`、`.githooks/`、`research/`、`spikes/`、`.mcp.json`、`CAPABILITIES.md`、除根目录 `DESIGN.md` 外各处的 `*.md`,以及 `android/` 下的改动;其余一切(含 `DESIGN.md`、`Package.resolved`、`Tests/`、`Resources/`、`scripts/`)都跑。动了 `android/` 在 worktree 的 `android/` 下跑 `./gradlew :app:testDebugUnitTest`;`proto/` 与 Android 的令牌文件 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(检查它的测试在 `swift test` 里)两项都跑。分支里没有 `android/gradlew` 时:develop 上已有就中止,提示先把 develop 合进分支;两边都没有才跳过 gradle 并说明。两项都要跑时先 Swift 后 gradle,任一失败即中止;一项都不用跑就跳过门禁。`post-merge` 看这次合并带进来的改动(合并提交相对第一父提交):全在 `android/` 下就不跑 `scripts/build-app.sh`,只打印一行提示,其余照旧构建部署。
- **Android 端**:gradle 构建要 `JAVA_HOME=/opt/homebrew/opt/openjdk@17`、`ANDROID_HOME=$HOME/Library/Android/sdk`(门禁对已设的不覆盖,没设的补上)。Android 不自动装机:`./gradlew :app:assembleDebug` 后 `adb install -r app/build/outputs/apk/debug/app-debug.apk`。截图测试(roborazzi)在 `testDebugUnitTest` 里默认是校验模式,和基线 png 对不上就红;界面有意改了才重录——删掉对应的旧 png,跑 `./gradlew :app:recordRoborazziDebug`,新基线随改动一起提交。
- `main` 是发布快照分支,只接收 develop 的合并(`git checkout main && git merge --no-ff develop`),不直提。
- 改了 `.githooks/` 下任何文件后必须重跑 `sh .githooks/install.sh`(钩子自检会兜底,但会中止当次命令)。
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree。
- Ruflo swarm 的 worktree 隔离与此流程契合:子代理在各自 worktree 工作,最终仍经 `git feat-done` 合并进 develop。

## 协作偏好(跨流程保留)

这些是用户对工作方式的要求,换任何流程都保留。

- **不问,做完汇报**(2026-12-19 用户定:「以后不要询问我,做完推送」):做事途中不向用户提问、不弹选项、不以「要你定」收尾;用户自己问的照答,他点名「这个我来定」的,把取舍写清等他的一句话。拿不准的按推荐做法先做(几个做法里挑代价小、撤得回的那个),收尾汇报里写明替他定了什么、为什么、想改怎么改。撤不回的、动到这个仓库和这台机器以外的事(删数据、拿用户的密钥发请求、对外发消息)不在「不问」的范围里:不问,也不做,汇报里说明留给他。2026-12-19 之前「提问带对比」「决策给显式选项」「起名必须拍板」那三条自此作废,但它们要的内容照旧要写——写成汇报,不写成问题。
- **先介绍背景再说事**:回答或汇报一个决定前,先用两三句说清涉及的机制、为什么现在要定。
- **汇报带「现状 → 改后」对比**:替用户做了一个决定时,先给现状/改后对照(大改动用表),写清还有哪几个做法、各自的代价、为什么选了这个。
- **说功能人话**:对用户用功能名和人话描述,不用工单编号、代号或内部缩写指代。
- **看代码就贴代码**:用户要看代码时把代码段直接贴进对话、分段加简评;链接只作导航。
- **发现≠定论**:汇报时把「新信息」与「适配度结论」分层;没数据就列缺口;被问「确定吗」先自核再答。
- **起名、改名**:任务里要起的名字按用户的命名口味定(非拼音、不用含义重叠的词),收尾汇报里列出来给他过目,他回一句就改;任务没要求的改名、迁移不做(2026-10-17 他只问了名字,我直接改了,已回滚)。任务要做的大改动同理:挑撤得回的做法先做,汇报里把这一件放在最前面说。
- **先读规范再推惯例**:往既有系统放内容前先找权威规范文件,不从目录名和先例反推。
- **每个改动都要评审**,「改动小」不豁免;装配类替换(接线、注册、环境变量)尤其靠评审兜底,脚本替换后必须 grep 验证落盘。
- **先对齐再执行**:用户说「先对齐需求」就只做对齐不动手——把方案、取舍、推荐写清楚给他看,等他的一句话;「先不动手」四字进入纯讨论模式。
- **设计口味**:争用先问能否结构性消除,消除不掉才上锁;给异质成员开特权通道说明层次放错了,重切层次而不是打补丁。
- **界面风格以仓库根的 `DESIGN.md` 为准(2026-12-16 用户定,ADR-0027)**:它只写原则和能复用的原子组件——视觉参照、颜色、字号、圆角、玻璃的做法、组件、要做与不要做(2026-12-17 用户定收成这样,ADR-0027 第 9 节);格式是 Google Labs 开源的 DESIGN.md(正文讲意图,YAML 令牌给数值)。某个界面由哪些组件拼成、各块怎么摆,写在 `docs/design/` 里按界面分的说明中(对话窗口、状态浮窗、放行卡、任务卡;`DESIGN.md`「Components」末尾有清单);实现细节(为什么不用系统控件、实测得到的限制)写在对应代码的注释里,不进这两处文档。改任何界面之前先读它;对话窗口、状态浮窗、放行卡、任务卡、指点工具栏这几处的说明也一起读(任务看板、设置窗口没有单独的说明);新元素从它的刻度里取值,要加新档先改它并写明理由;发现代码与它不一致就对齐代码,这次不对齐就在票里写明原因。改了玻璃上的东西,要在亮、暗两种桌面上上屏看过——它浮在用户的桌面上,桌面不受控。同一个视觉概念全应用只留一种做法,不要一处一种。`DESIGN.md` 文件头的令牌生成 Mac 的 `Sources/StatusSurface/DesignTokens.swift` 与 Android 的 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(都不要手改):改了文档里的数值就跑 `VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests`,两份一起重新生成,不重新生成那条测试会红(两份都比对)。界面代码里不写死字号、圆角、白阶(`system(size:)`、`cornerRadius:`、`Color.white.opacity`),一律从 `DesignTokens` 里取,要加新的一档先给 `DESIGN.md` 加令牌;写了扫描测试(`Tests/VelaTests/DesignLiteralScanTests.swift`)会红,报出文件与行号(ADR-0029)。检查命令 `npx @google/design.md lint DESIGN.md` 不进合并门禁,动了 DESIGN.md 在评审时手动跑一次(它不懂半透明底的合成,对半透明底报的对比度警告都是误报,可以忽略;别的警告要处理)。
- 中文交流;代码注释与标识符随代码库惯例。
