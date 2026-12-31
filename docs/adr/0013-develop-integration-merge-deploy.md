# develop 集成流程:worktree 功能流 + 合并即部署

2026-10-22 从 NemoNotch 移植并按 Vela 适配(无远端、SwiftPM、单人项目):主检出常驻 develop 只收合并(`git feat`/`git feat-done` worktree 流 + swift test 门禁),post-merge 钩子识别 develop 上的集成合并并自动 `scripts/build-app.sh` 构建、VelaDev 签名、装 /Applications 重启;main 退为发布快照分支,只收 develop 的合并且**强制 --no-ff**(`branch.main.mergeoptions`)——fast-forward 不产生提交、所有钩子都不跑,不堵住它 main 管制就是空话。评审/文档对账/lint 门禁明确不移植(单人项目)。2026-12-23 更新:lint 门禁改为接入(用户提出;SwiftLint 扫一遍只要 1–2 秒),SwiftLint 只用白名单规则抓可能是真错的,SwiftFormat 只查排版,见 `.githooks/lint.sh`;Kotlin 同日接入,用 `android/` 工程自带的 Spotless 与 Android Lint;评审与文档对账仍不移植。

**合并来源校验落在 commit-msg,而非看起来更自然的位置**:git ≥2.54 实测,pre-merge-commit 运行时 MERGE_MSG/MERGE_HEAD/MERGE_MODE 全部未落盘(解析必得空),干净合并的自动提交又不走 pre-commit;commit-msg 两种合并路径都跑、$1 即真实信息文件、且此刻 MERGE_HEAD 已落盘。来源以 MERGE_HEAD 精确匹配本地分支 tip 为准(防 `-m` 伪造信息),信息解析只作兜底。pre-merge-commit 是**故意的空操作**占位,别"修"它。

## Consequences

- 合并=部署;构建失败不回滚合并,手动重跑 scripts/build-app.sh。
- 改 .githooks/ 后必须 `sh .githooks/install.sh`;freshness 副本自检在全部钩子入口兜底,过期会重装并换成新版接着跑(2026-12-31 起;原来是中止当次命令,合并改了钩子自己的分支时会停在半路)。

2026-12-24 更新:**签名从本机自签的 VelaDev 换成苹果签发的 Apple Development 证书**(用户当天在 Xcode 里建,免费账号)。起因:用户问为什么每次跑完测试都要输密码。查到的是合并后自动重装的新版一启动就读钥匙串;自签证书的签名里没有开发者团队编号,登录钥匙串只能按某一次构建认程序,重新构建就要用户重新输密码放行,点「始终允许」只对那一次构建有效。实测(登录钥匙串,同一标识、两次不同的构建,一个存一个读,关掉弹窗):自签的读不到(-25293),苹果开发证书的直接读到。`scripts/build-app.sh` 默认挑一张有效的,按指纹签;一张有效的都没有就停下报错,不退回自签——身份一变,辅助功能、录屏这些系统授权全部作废。代价:换的这一次要重新授权一遍;证书约一年到期,到期后部署会在开头挑证书时停下(旧版照常在跑),在 Xcode 里再建一张即可。没选的:加一个不随版本变的小程序专门读密钥(多一个要维护的程序,还得防别的程序借它读);密钥存普通文件(Agent 跑的命令读得到)。
