---
name: vela-workflow
description: Vela 的开发工作流:开分支、提交、跑测试、合并部署、推送、Android 构建怎么操作。在本仓库改任何文件(代码、文档、配置)之前先加载。
---

# Skill: vela-workflow
# Vela 开发工作流

规矩在 `AGENTS.md`「开发流程」(谁来做、什么时候评审、测试写多少、跑几次),这里只放操作事实:命令怎么敲、门禁查什么、卡住了怎么逃生。钩子的实现细节见 `docs/agents/develop-flow.md` 与 `.githooks/` 各文件头。

## 一次任务

1. 主检出 `git feat <name>` 开工(建 `.worktree/<name>` 与 `feature/<name>`,自动装依赖;失败按提示重跑 `worktree-setup.sh`),`cd .worktree/<name>`。
2. 读完相关代码再改;改完自己把 diff 读一遍。
3. 跑测试:照 `AGENTS.md`「跑测试按次算」。盯自己那几条用 `swift test --filter <正则>`;想先看门禁会挑哪些用 `git feat-test --list`(要编译,算重活)。
4. 在 worktree 里提交(主检出直提会被 pre-commit 拦)。pre-commit 用 SwiftLint 与 SwiftFormat 查暂存的 `.swift`(规则 `.swiftlint.yml`、`.swiftformat`,格式不过跑提示的修复命令再 `git add`),暂存了 `android/` 的 Kotlin 时用工程自带的 Spotless 查。
5. 回主检出 `git feat-done <name>`:要求 worktree 干净 → lint 与格式检查 → 测试门禁 → `merge --no-ff` → 清理、拆 worktree → 推送 develop。合并进 develop 触发 `post-merge` 自动 `scripts/build-app.sh`(构建 + 苹果开发证书签名 + 装 /Applications + 重启)。Vela 有一轮没做完时不打断:新版放在 `.build/install/`,后台等它做完再换,最多 6 小时(记录在同目录的 `waiter.log`)。

做完推送(2026-12-19 用户定,不用问):`git feat-done` 合并完自动 `git push origin develop`,只推 develop、不动 `main`;它会先列出要推的提交——别的会话并行合进来的会一起推上去,数字和先前汇报对不上就照实写。没推成(落后、超时、被拒)按输出的提示处理。

## 测试怎么跑

- `git feat-test`(在 worktree 里跑):先编译,再按编译器的索引从改动的函数沿「谁用到它」找到测试,只跑这些;`--list` 只看会跑哪些,`--all` 全部跑。每次跑完往 `.build/test-summary.log` 追加几行:挑中多少条、几个模块,或改成全部跑的原因,以及通过没通过。
- 它会自己改成全部跑并说明原因:动了 `Package.swift`、`Package.resolved`,编译索引缺失或比源码旧,找不到启动测试模块要用的零件,挑出来一条都对不上。规则与调用关系里看不出来的几种见 `.githooks/affected-tests.py` 文件头。新写「直接读仓库里文件」的测试(用 `#filePath` 定位仓库),在那一行末尾写 `// feat-test 读:目录/`,否则它每次都跑。要全量把关时 `VELA_FULL_TESTS=1 git feat-done <name>`。
- 写代码时不必单独跑 `git feat-test`,`git feat-done` 的门禁用的就是它。
- Android 在 `android/` 下用 `./gradlew :app:testDebugUnitTest --tests <类或方法>`;门禁里动了 `android/` 仍跑全部。

## 重活全机排队

`.githooks/queue.pl`:`swift build` / `swift test`、gradle、`git feat-test`、`git feat-done` 按到达顺序跑。没有在跑的直接开跑;有在跑的,现量 2 秒 CPU,占用低于 50%、前一个已跑满 30 秒、又不是同一个工作树,才一起跑,最多 3 个(改 `git config vela.queueCpu`、`vela.queueWarmup`、`vela.queueMax`;`queueMax` 设 1 就是一次一个);量不出 CPU 按忙算。`git feat-done` 整个收尾只排一次、占到结束;其中只有动主检出的那一段(合并、部署、推送)互斥,撞上了最多等 `VELA_MERGE_WAIT` 秒(默认 2400,到点退出 75),测完之后分支又有新提交就不合并。只问版本与路径的、只查 Kotlin 排版的、`swift run` / `swift package` 不排。Claude Code 会话开始时钩子把 `.githooks/queue-bin/` 放到 PATH 最前,照常敲就行;ZCode 里敲 `git queue swift …`。`git queue` 不带参数看在跑、排队、最近跑完的(流水在 git 公共目录的 `vela-queue/log`)。排队最多 `VELA_QUEUE_LIMIT` 秒(默认 3600,到点退出 75);轮到后最多 `VELA_QUEUE_RUN_LIMIT` 秒(默认 2700,`git feat-test` 7200、`git feat-done` 10800,到点 124)。停掉重来,600 秒内同一工作树回到原位。不看 CPU 就能同时跑几个是 `git config vela.queueSlots`(默认 1);应急不排 `VELA_SKIP_QUEUE=1`。外面别再套 `timeout`(时限由排队脚本管),别写 `/usr/bin/swift`、`/usr/bin/timeout` 这种绝对路径,也别用 `xcrun swift`、登录 shell(`zsh -l`)(都会绕过排队)。

## 门禁按改动路径分流

`git feat-done` 看分支相对 develop 改了哪些路径(改名按「删旧 + 加新」两条算;ADR-0036 第 5 节,判断在 `.githooks/change-plan.sh`)。Swift 测试反着判:只有确定无关的路径不跑——`docs/`、`.claude/`、`.claude-flow/`、`.githooks/`、`.kit/`、`research/`、`spikes/`、`.mcp.json`、`CAPABILITIES.md`、除根目录 `DESIGN.md` 外各处的 `*.md`,以及 `android/` 下的改动;其余一切(含 `DESIGN.md`、`Package.resolved`、`Tests/`、`Resources/`、`scripts/`)都跑。动了 `android/` 在 worktree 的 `android/` 下跑 `./gradlew :app:testDebugUnitTest`;`proto/` 与 `android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt`(检查它的测试在 `swift test` 里)两项都跑。分支里没有 `android/gradlew` 时:develop 上已有就中止,提示先把 develop 合进分支;两边都没有才跳过 gradle 并说明。先 Swift 后 gradle,任一失败即中止;一项都不用跑就跳过门禁。`post-merge` 看这次合并带进来的改动(合并提交相对第一父提交):全在 `android/` 下就不跑 `scripts/build-app.sh`,只打印一行提示。

## 逃生口(应急,别常用)

- `VELA_HOOK_DEBUG=1` — post-merge 只打印将执行的命令,不真构建
- `VELA_SKIP_TESTS=1` — 跳过测试门禁(Swift 与 gradle 两项都跳)
- `VELA_SKIP_FRESHNESS=1` — 跳过钩子副本一致性自检
- `VELA_FULL_TESTS=1` — Swift 测试全部跑,不挑
- `VELA_ALLOW_DIRTY=1` — worktree 有未提交改动也收尾(合并只带走已提交部分)
- `VELA_SKIP_PUSH=1` — 收尾不推送
- `VELA_SKIP_QUEUE=1` — 重活不排队,直接跑
- `VELA_SKIP_LINT=1` — 提交与收尾都不跑 lint 与格式检查(Swift、Kotlin 一起跳)
- `git commit --no-verify` / `git merge --no-verify`

## Android 端

gradle 构建要 `JAVA_HOME=/opt/homebrew/opt/openjdk@17`、`ANDROID_HOME=$HOME/Library/Android/sdk`(门禁对已设的不覆盖)。Android 不自动装机:`./gradlew :app:assembleDebug` 后 `adb install -r app/build/outputs/apk/debug/app-debug.apk`。截图测试(roborazzi)在 `testDebugUnitTest` 里默认是校验模式,和基线 png 对不上就红;界面有意改了才重录——删掉对应的旧 png,跑 `./gradlew :app:recordRoborazziDebug`,新基线随改动一起提交(所有画到这个组件的地方都要找全再录)。

## 其它

- 改了 `.githooks/` 下任何文件后重跑 `sh .githooks/install.sh`(钩子自带副本一致性自检,过期会自动重装并换成新版接着跑;分支改了钩子或收尾脚本自己,照常 `git feat-done`,不用带 `VELA_SKIP_FRESHNESS`)。改了哪个脚本,就跑 `.githooks/tests/` 里对应用例(各自文件头写了怎么跑、要多久;它们在临时仓库里做,不碰真仓库)。
- 记忆只经 MCP 工具读写(`memory_search` / `memory_store`),两者都按进程当前目录找 `.swarm/`,所以一律在主检出启动会话;子代理共用主会话的 MCP 进程,不受影响。
- 性能相关的改动先量基线再改,没量过不说变快。
- `main` 是发布快照分支,只接收 develop 的合并(`git checkout main && git merge --no-ff develop`),不直提。
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree。
