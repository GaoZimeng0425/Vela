# Vela

macOS 原生语音 agent 应用(Swift / SwiftPM)。产品代码在 `Sources/`(16 个模块)与 `Tests/`;构建部署脚本在 `scripts/`(`scripts/build-app.sh` = 构建 + VelaDev 签名 + 装 /Applications + 重启);领域上下文见 `CONTEXT.md`,架构决策见 `docs/adr/`,调研笔记在 `docs/research/`。

本文件是两个宿主共用的协作规则:ZCode 直接读它;Claude Code 经 `CLAUDE.md` 顶部的 `@AGENTS.md` 引入。产品代码不因开发流程变化而改动。

## 开发流程:Ruflo(2026-10-25 起)

开发流程由 Ruflo 承担。Claude Code 是主宿主,ZCode 是辅宿主。

- **Claude Code**:按 `CLAUDE.md`(Ruflo 生成的协调协议)工作。hooks、89 个 agent、31 个 skill、命令组,以及 SPARC / DDD / ADR / 测试生成 / 安全审计 / 文档 / 成本追踪 / AgentDB 记忆 / swarm / mods / console 共 11 个插件,都在 `.claude/` 与 `.claude/settings.json`(项目作用域,首次可信启动时自动从 `ruvnet/ruflo` 市场安装)。MCP server 由项目级 `.mcp.json` 注册,锁 `ruflo@3.63.0`。
- **ZCode**:同一个 Ruflo MCP server 由 `.zcode/config.json` 工作区级注册,工具以 `mcp__ruflo__*` 出现;`.zcode/skills` 是指向 `.claude/skills` 的符号链接,两宿主读同一套 skills。ZCode 没有 Ruflo 的 hooks 与自动路由:重流程(规格 → 架构 → 实现 → 测试 → 评审)在 Claude Code 跑;ZCode 侧做阅读、问答、小修,以及用 Ruflo 记忆工具(`memory_*` / `agentdb_*`)读写跨会话记忆。
- **需求进入方式不变**:用户只说人话提事;agent 负责路由与落地,用户不碰 git。
- **CLI 用 npm 全局安装并锁版本**(Ruflo 官方安装方式;试过 bun,钩子查找与安装脚本处理都不如 npm 顺):`npm install -g ruflo@<ver> --allow-scripts=agentdb,agentic-flow,better-sqlite3,argon2,hnswlib-node,onnxruntime-node,protobufjs,@google/genai,sharp,tldjs,@claude-flow/cli`——新版 npm 默认拦依赖的安装脚本(SQLite 原生模块等),一次性放行,不改 npm 全局配置;依赖清单变了以 npm 的 `allow-scripts` 警告为准。全局包跟随 fnm 当前 Node 版本,换 Node 大版本后重装。`.claude/helpers/` 的钩子经 npm 全局前缀找到这份;没有它时退回不锁版本的 `npx`(状态栏脚本不认嵌套布局,始终走 `npx --prefer-offline @claude-flow/cli`,只影响显示)。手动调 CLI 一律用 `ruflo …`,不照 `CLAUDE.md` 示例里的 `npx …@latest`。
- **Ruflo 的 Claude 配置只放项目级**:钩子、插件、MCP、状态栏都在本仓库 `.claude/` 与 `.mcp.json`,不进 `~/.claude/`——其他项目用别的工作流。`ruflo init` 曾往全局 `~/.claude/CLAUDE.md` 写入下面这段,已移到这里:
  - 多文件任务或复杂功能时,用 ToolSearch 找并调用 Ruflo 的 MCP 工具;常用 `memory_store`、`memory_search`、`hooks_route`、`swarm_init`、`agent_spawn`。
  - 开工前看 system-reminder 里的 `[INTELLIGENCE]` 模式建议。
- **升级 Ruflo**:同时改 `.mcp.json` 与 `.zcode/config.json` 里的版本号,按上面的命令全局装新版本,再在仓库根跑 `ruflo init upgrade`;升级后检查 `CLAUDE.md` 顶部的 `@AGENTS.md` 仍在、`~/.claude/` 没被写入 Ruflo 内容。Ruflo 近乎每日发版,只用锁定版本。
- **运行时数据已 gitignore**:`.claude-flow/data|logs|sessions/`、`.swarm/`、仓库根的 `ruvector.db`、`.claude/settings.local.json`。随仓库提交的是 `CLAUDE.md`、`.mcp.json`、`.claude/`、`.claude-flow/config.yaml` 与 `CAPABILITIES.md`。
- 不接 Ruflo 的云端服务(flow-nexus / ruOS / Managed Agents);相关 skill 已移除,本地能力足够。

## Git 流程:develop 集成 + worktree 功能流(合并即部署)

搬自 NemoNotch(2026-10-22),细节与逃生口见 `.githooks/` 各文件头注释与 `docs/agents/develop-flow.md`。**Agent 改完代码不要在主检出直接 commit —— pre-commit 会拦。**

- 主检出常驻 `develop`,只接收合并;所有提交发生在 feature worktree:`git feat <name>` 开工 → `cd .worktree/<name>` 开发提交 → 回主检出 `git feat-done <name>` 收尾(测试门禁 → 合并 → 拆 worktree)。
- 合并进 develop 触发 `post-merge` 钩子自动 `scripts/build-app.sh`(构建 + VelaDev 签名 + 装 /Applications + 重启)。干跑验证:`VELA_HOOK_DEBUG=1`;跳过测试门禁:`VELA_SKIP_TESTS=1`。
- `main` 是发布快照分支,只接收 develop 的合并(`git checkout main && git merge --no-ff develop`),不直提。
- 改了 `.githooks/` 下任何文件后必须重跑 `sh .githooks/install.sh`(钩子自检会兜底,但会中止当次命令)。
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree。
- Ruflo swarm 的 worktree 隔离与此流程契合:子代理在各自 worktree 工作,最终仍经 `git feat-done` 合并进 develop。

## 协作偏好(跨流程保留)

这些是用户对工作方式的要求,换任何流程都保留。

- **先介绍背景再说事**:回答或提问前先用两三句说清涉及的机制、为什么现在要决定。
- **提问带「现状 → 改后」对比**:需要用户决策时先给现状/改后对照(大改动用表),每个选项写清改了会怎样。
- **决策给显式选项**:2–4 个、各带代价说明、推荐置顶、不代选;不要以「你定」收尾。
- **说功能人话**:对用户用功能名和人话描述,不用工单编号、代号或内部缩写指代。
- **看代码就贴代码**:用户要看代码时把代码段直接贴进对话、分段加简评;链接只作导航。
- **发现≠定论**:汇报时把「新信息」与「适配度结论」分层;没数据就列缺口;被问「确定吗」先自核再答。
- **起名、改名、迁移、大动作必须用户明确拍板**(「就用 X,改」);用户命名口味:非拼音、不用含义重叠的词。
- **先读规范再推惯例**:往既有系统放内容前先找权威规范文件,不从目录名和先例反推。
- **每个改动都要评审**,「改动小」不豁免;装配类替换(接线、注册、环境变量)尤其靠评审兜底,脚本替换后必须 grep 验证落盘。
- **先对齐再执行**:用户说「先对齐需求」就只做对齐不动手;「先不动手」四字进入纯讨论模式。
- **设计口味**:争用先问能否结构性消除,消除不掉才上锁;给异质成员开特权通道说明层次放错了,重切层次而不是打补丁。
- 中文交流;代码注释与标识符随代码库惯例。
