# Vela

macOS 原生语音 agent 应用(Swift / SwiftPM)。产品代码在 `Sources/`(22 个库 + 1 个可执行)与 `Tests/`;构建部署脚本在 `scripts/`(`scripts/build-app.sh` = 构建 + 苹果开发证书签名 + 装 /Applications + 重启);领域上下文见 `CONTEXT.md`,架构决策见 `docs/adr/`,界面风格见仓库根的 `DESIGN.md`,调研笔记在 `docs/research/`。Android 端「Vela」在 `android/`(Kotlin + Compose,包名 `com.gaozimeng.vela.android`),两端共用的契约在 `proto/`:改 `proto/` 要在同一个提交里把两端一起改(ADR-0036)。Mac 端的生成代码在 `Sources/RemoteBridgeProto/`,不手改:改完 `proto/` 跑 `scripts/gen-proto.sh` 重新生成,漏了的话契约对账测试会红。

本文件是 Claude Code 和 ZCode 共用的唯一一份协作规则,只放每次都要守的规矩和目录;细节在下面的技能里,用到再读。不要新建 `CLAUDE.md`:有了它,Claude Code 就不读本文件。

## 目录

| 要做什么 | 去哪看 |
|---|---|
| 改任何文件:分级、提交、测试、合并、推送、Android | 技能 `vela-workflow`(`.claude/skills/vela-workflow/SKILL.md`) |
| 写代码、改代码 | 技能 `ub-mode`(`.claude/skills/ub-mode/SKILL.md`,来自 [unclebob/ub-mode](https://github.com/unclebob/ub-mode)),开发时一律遵循,见下面「开发遵循 ub-mode」 |
| 改界面 | 技能 `vela-ui`,以及 `DESIGN.md`、`docs/design/`;Mac 界面再加技能 `apple-hig`,与 `DESIGN.md` 冲突时以它为准 |
| 写 Mac 端代码 | 窗口、菜单、权限、录屏、AppKit、签名公证看技能 `axiom-macos`;SwiftUI 看 `swiftui-specialist`、`swiftui-whats-new-27`;卡顿、占用高看 `xctrace` |
| 写 Android 端代码 | Kotlin 看技能 `kotlin-concurrency-and-flow`(协程与 Flow)、`kotlin-control-flow`、`kotlin-api-design`;Compose 看 `compose-state-and-effects`、`compose-component-design`、`compose-animations`、`compose-ui-testing-patterns`、`jetpack-compose-performance`;长什么样仍照 `vela-ui` 与 `DESIGN.md` |
| 换机器、升级 Ruflo、工具或钩子出问题 | 技能 `ruflo-setup` |
| 领域词汇与上下文 | `CONTEXT.md` |
| 架构决策 | `docs/adr/` |
| Git 钩子与逃生口 | `docs/agents/develop-flow.md`、`.githooks/` 各文件头 |

技能没自动加载时,直接读对应的 `SKILL.md`。第三方技能的说法与本文件冲突时,以本文件为准(比如它们叫你向用户提问、给选项,仍照「不问,做完汇报」)。

## 开发流程

开工先加载 `vela-workflow`。任何时候都要守的几条:

- **先调研,有了精确好用的方案再动手;对照 DSH 只针对 Mac 端的 agent harness 领域**(2026-12-28 用户定,原话「以后 agent 相关的需求, 都要对照 DSH, AGENTS.md 里写清楚, 一定要先调研, 有一个精确的好用的方案再动手, 不用浪费我的时间」;2026-12-30 用户把范围收窄,原话「调用 DSH 只针对 mac 端的 agent harness 领域」):
  - 算 harness 领域的:Mac 端让 agent 跑起来的那一圈(循环、工具、审批与权限、沙箱、会话、上下文与压缩、子智能体、skill、MCP、插件、钩子、定时、系统提示词、模型调用等)。
  - 不算的:Android 端(`android/`),以及 Mac 端 harness 以外的(界面、录音与语音等)。这些照旧先调研、有了方案再动手,只是方案里不必写 DSH 对照。
  - 一条需求两头都沾的(比如 Mac 端 harness 加能力、Android 端展示;或机制在 harness、长相在界面),拆开判:只有落在 Mac 端 harness 那一半的要写对照。
  - DSH = DeepSeek Harness,本机在 `~/Learn/agents/coding-agents/deepseek-harness`。先在 `docs/subsystems/README.zh.md` 找到对应的那篇(循环在 `core.zh.md`),再读 `packages/` 里的源码,不凭印象说。
  - harness 领域的需求,方案写明:DSH 怎么做(到文件和函数)、Vela 现在怎么做、照搬哪些、哪里有意不同和为什么、系统自带或别家有没有更简单的做法、大概多少代码。DSH 没有的也写一句。没有这样一份方案不写代码(改错字、一两行的明显修复除外)。
- 需求进入方式:用户只说人话提事,agent 负责路由与落地,用户不碰 git。
- **开发遵循 ub-mode**(2026-12-30 用户定,原话「以后开发的时候要遵循 ub-mode」):写或改代码前先加载技能 `ub-mode`,照它的次序做——先做成、再做对、再照惯例。要点:动手前想清数据形状;交解决问题的最小改动;先写会红的测试再改代码(测不了就不写坏测试);按能验证的小步推进;修根因不糊表面;加东西之前先减;测行为不测实现;做完留一份「做了什么、为什么」的日志。它的三个配套工具(crapper、dryer、mutator)本机没装,对应三条按原则人工做(函数小而单一、不重复、测得到行为),不为此停工。与别处冲突时以本文件为准:提交只进 worktree 的分支、经 `git feat-done` 合并并推送 develop、不动 `main`;测试只跑牵连到的;日志并进收尾汇报,不单列。
- 新功能、改 3 个以上文件、跨模块重构、改公开接口、涉及安全或性能:按 `vela-workflow` 里的 Ruflo 官方流程组队,不一个人闷头做。
- 不在主检出提交:`git feat <name>` 开工,在 `.worktree/<name>` 里改,回主检出 `git feat-done <name>` 合并。
- 合并进 develop 会自动构建并重启 Vela。`git feat-done` 合并后会自动推送 develop,汇报时照它列出的提交写;不动 `main`。
- 只跑改动牵连到的测试(2026-12-24 用户定):Swift 在 worktree 里用 `git feat-test`,它按调用关系挑出这次改动走得到的测试;`git feat-done` 的门禁用的是同一套,不再每次全量。
- 临时文件一律放在所在 worktree 的 `.build/tmp/` 里,拆 worktree 时一起删(2026-12-30 用户定,原话「所有的临时文件, 不管是测试还是什么, 都应该在 .worktree 里, 销毁的时候一起删除, 这是原则」):不写 `/tmp`、系统临时目录、`~/Library`。Swift 测试用 `TestTempRoot.url`,设置仓的名字用 `TestTempRoot.suiteName`(直接写会让扫描测试红);钩子脚本用 `vela_mktemp`;agent 自己的草稿、探针、截图也放这里。装好的 Vela 运行时用的临时文件不在此列。
- 重活(`swift build` / `swift test`、gradle、`git feat-test`、`git feat-done`)全机排队,一次跑一个:在 Claude Code 里照常敲就行,看现状用 `git queue`;外面别再套 `timeout`(时限由排队脚本管),别写 `/usr/bin/swift`、`/usr/bin/timeout` 这种绝对路径,也别用 `xcrun swift`、登录 shell(`zsh -l`)(都会绕过排队);ZCode 里直接敲 `swift` 时前面加 `git queue`。
- 开工前用 Ruflo 的 `memory_search` 查记忆,有非显而易见的结论用 `memory_store` 写回(namespace `patterns`)。
- Claude Code 和 ZCode 都在主检出启动。
- 签名和密钥检查来自各 Mac 项目共用的 `.kit/`(源头在 `macos-playbook/kit`,用它的 `kit.sh sync` 更新,不在本仓手改);不自己调 `codesign`,不换证书。
- 只做被要求的事;不主动新建文档;单个文件尽量不超过 500 行;不提交密钥和 `.env`;提交信息不加 `Co-Authored-By`。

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
- 中文交流;代码注释与标识符随代码库惯例。
