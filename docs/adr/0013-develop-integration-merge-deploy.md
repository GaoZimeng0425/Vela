# develop 集成流程:worktree 功能流 + 合并即部署

2026-10-22 从 NemoNotch 移植并按 Vela 适配(无远端、SwiftPM、单人项目):主检出常驻 develop 只收合并(`git feat`/`git feat-done` worktree 流 + swift test 门禁),post-merge 钩子识别 develop 上的集成合并并自动 `scripts/build-app.sh` 构建、VelaDev 签名、装 /Applications 重启;main 退为发布快照分支,只收 develop 的合并且**强制 --no-ff**(`branch.main.mergeoptions`)——fast-forward 不产生提交、所有钩子都不跑,不堵住它 main 管制就是空话。评审/文档对账/lint 门禁明确不移植(单人项目)。2026-12-23 更新:lint 门禁改为接入(用户提出;SwiftLint 扫一遍只要 1–2 秒),SwiftLint 只用白名单规则抓可能是真错的,SwiftFormat 只查排版,见 `.githooks/lint.sh`;Kotlin 同日接入,用 `android/` 工程自带的 Spotless 与 Android Lint;评审与文档对账仍不移植。

**合并来源校验落在 commit-msg,而非看起来更自然的位置**:git ≥2.54 实测,pre-merge-commit 运行时 MERGE_MSG/MERGE_HEAD/MERGE_MODE 全部未落盘(解析必得空),干净合并的自动提交又不走 pre-commit;commit-msg 两种合并路径都跑、$1 即真实信息文件、且此刻 MERGE_HEAD 已落盘。来源以 MERGE_HEAD 精确匹配本地分支 tip 为准(防 `-m` 伪造信息),信息解析只作兜底。pre-merge-commit 是**故意的空操作**占位,别"修"它。

## Consequences

- 合并=部署;构建失败不回滚合并,手动重跑 scripts/build-app.sh。
- 改 .githooks/ 后必须 `sh .githooks/install.sh`;freshness 副本自检在全部钩子入口兜底,过期会中止当次命令。
