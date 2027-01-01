# develop 集成流程(worktree 功能流 + 合并即部署)

2026-10-22 从 NemoNotch 移植。本文给人类读者速览;agent 版规则在 AGENTS.md,实现细节与逃生口在 `.githooks/` 各文件头注释。

## 分支模型

- **develop**:日常集成分支,主检出常驻,只接收合并 —— 合并即自动构建装 /Applications
- **main**:发布快照分支,想留里程碑时 `git checkout main && git merge --no-ff develop`,不直提;main 的合并被强制 --no-ff(install.sh 配置),fast-forward 绕不过钩子校验

## 日常循环

1. `git feat <name>` — 在 `.worktree/<name>` 建 `feature/<name>` 工作树(基于最新 develop),再跑 `worktree-setup.sh`:检查工具、克隆主检出的 SwiftPM 依赖缓存、`swift package resolve`。装依赖失败时 worktree 保留,按提示单独重跑
2. `cd .worktree/<name>` — 在里面开发、提交,测试用 `git feat-test`(只跑改动牵连到的,每次跑完往 `.build/test-summary.log` 记下挑中几条、或为什么改成全部跑;编译、测试这类重活全机排队,`git queue` 看现状,规则见 `.githooks/queue.pl` 文件头)(主检出直提会被 pre-commit 拦);pre-commit 还用 SwiftLint 查本次暂存的 `.swift`(查暂存内容,合并提交不查;规则见 `.swiftlint.yml`,只抓可能是真错的,外加一行最多 160 字符(长字符串、长正则放行);没装只提示)。同时用 SwiftFormat 查排版(`.swiftformat`,只查不改,按提示的命令修)。暂存了 `android/` 的 Kotlin 时用工程自带的 Spotless 查排版(规则在 `android/app/build.gradle.kts`,不另装 ktlint)
3. 回主检出 `git feat-done <name>`:
   - 整个收尾先排全机的重活队,轮到后占住到部署结束;几个收尾可以同时测(CPU 闲时),动主检出的那一段(合并、部署、推送)一次一个,撞上了就等(锁在共享 git 目录);worktree 有未提交或未跟踪的改动时直接中止
   - 先过 SwiftLint 与 SwiftFormat:查分支改过的 `.swift`(改了某个工具的配置,它就查全部),不过或没装(`brew install swiftlint swiftformat`)就中止;分支里还没有对应配置文件时跳过那个工具,先合 develop。动过 `android/`(文档除外)再全量跑 `spotlessCheck` 与 `:app:lintDebug`(Android Lint 只有错误会拦,警告不拦;要编译,首次约三分钟);缺 JDK 17 或 Android SDK 就中止
   - 测试门禁按改动路径分流(规则在 `.githooks/change-plan.sh` 文件头):只动了文档与开发配置(`docs/`、`*.md` 但不含 `DESIGN.md`、`.claude/`、`.githooks/` 等)跳过门禁;动了 `android/` 跑 `./gradlew :app:testDebugUnitTest`;动了 `proto/` 或 Android 的令牌文件 `DesignTokens.kt` 两项都跑;其余一切跑 Swift 测试——只跑改动牵连到的那些(`git feat-test`,2026-12-24 用户定;怎么挑见 `.githooks/affected-tests.py` 文件头,找不准就全部跑并说明原因)。先 Swift 后 gradle,任一项不过不合并。分支里没有 `android/gradlew` 而 develop 上已有时中止,先把 develop 合进分支;两边都没有才跳过 gradle
   - 自动 stash/恢复主检出脏改动 → `merge --no-ff` 进 develop → 结束残留进程、删依赖与构建产物 → 拆 worktree、删分支
   - post-merge 钩子识别集成合并 → 自动 `scripts/build-app.sh`(构建 + 苹果开发证书签名 + 装 /Applications + 重启;Vela 有一轮没做完时不打断,`scripts/install-app.sh` 在后台等它做完再换,最多 6 小时);这次合并的改动全在 `android/` 下时不构建(Android 不自动装机,手动 `adb install -r`);只改了上面跳门禁的那类路径(文档与开发配置,不进安装包),合并时带 `VELA_HOOK_DEBUG=1`,不构建也不重启
   - 最后自动 `git push origin develop`(2026-12-19 用户定):先 fetch、列出要推的提交,落后于远端就不推。别的会话并行合进来的会一起推上去,汇报里照实写

装依赖、拉取、测试、构建、推送都有时间上限(`.githooks/limits.sh`),到上限按失败处理并说明停在哪。

## 逃生口(应急,别常用)

- `VELA_HOOK_DEBUG=1` — post-merge 只打印将执行的命令,不真构建
- `VELA_SKIP_TESTS=1` / `VELA_SKIP_FRESHNESS=1` — 跳过对应检查(`VELA_SKIP_TESTS` 同时跳过 Swift 与 gradle 两项)
- `VELA_FULL_TESTS=1` — 反过来:Swift 测试全部跑,不挑
- `VELA_ALLOW_DIRTY=1` — worktree 有未提交改动也收尾(合并不带它们,worktree 保留)
- `VELA_SKIP_PUSH=1` — 收尾不推送
- `VELA_SKIP_QUEUE=1` — 重活不排队,直接跑
- `VELA_SKIP_LINT=1` — 提交与收尾都不跑 lint 与格式检查(Swift、Kotlin 一起跳)
- `git commit --no-verify` / `git merge --no-verify`

## 维护

- 改了 `.githooks/` 任何文件后重跑 `sh .githooks/install.sh`(钩子自带副本一致性自检,过期会自动重装并换成新版接着跑)
- 只改排版的提交记在 `.git-blame-ignore-revs`,`install.sh` 配好后 `git blame` 自动跳过它们
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree
