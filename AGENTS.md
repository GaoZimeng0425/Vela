# Vela

## Agent skills

Engineering workflow skills (Matt Pocock's) live in `.zcode/skills/`; Claude Code loads the same files through the `.claude/skills` symlink, so edit them in `.zcode/skills/` only.

These skills are this repo's workflow. Where they overlap global rules or agents (planner, tdd-guide, code-reviewer), the skill wins: test-first work runs `tdd`, reviews run `code-review`, `CONTEXT.md`/ADR edits run `domain-modeling`.

**Choosing a flow** (planning work, or unsure which skill fits): read `.zcode/skills/ask-matt/SKILL.md`, the router.

### Issue tracker

Issues are tracked as local markdown files under `.scratch/`. See `docs/agents/issue-tracker.md`.

### Triage labels

Default five canonical labels (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `CONTEXT.md` plus `docs/adr/` at the repo root. See `docs/agents/domain.md`.

## Git 流程:develop 集成 + worktree 功能流(合并即部署)

搬自 NemoNotch(2026-10-22),细节与逃生口见 `.githooks/` 各文件头注释。**Agent 改完代码不要在主检出直接 commit —— pre-commit 会拦。**

- 主检出常驻 `develop`,只接收合并;所有提交发生在 feature worktree:`git feat <name>` 开工 → `cd .worktree/<name>` 开发提交 → 回主检出 `git feat-done <name>` 收尾(测试门禁 → 合并 → 拆 worktree)。
- 合并进 develop 触发 `post-merge` 钩子自动 `scripts/build-app.sh`(构建 + VelaDev 签名 + 装 /Applications + 重启)。干跑验证:`VELA_HOOK_DEBUG=1`;跳过测试门禁:`VELA_SKIP_TESTS=1`。
- `main` 是发布快照分支,只接收 develop 的合并(`git checkout main && git merge --no-ff develop`),不直提。
- 改了 `.githooks/` 下任何文件后必须重跑 `sh .githooks/install.sh`(钩子自检会兜底,但会中止当次命令)。
- `git feat-gc` 清理已合并的化石分支;`git feat-list` 列 worktree。

## Code intelligence: ripwire + ast-grep

全局 `~/.zcode/AGENTS.md` 已把两工具固化为所有项目的强制反射（接手任务先 `ripwire .` + `--for`，改完 `--edit-check` → `--quality-delta` → `--test-gate`），本仓库照办，命令细节见全局文件，此处不重复。两工具已在此仓库实测可用：ripwire 索引 315 文件 / 3528 符号，ast-grep `--lang swift` 正常出匹配。
