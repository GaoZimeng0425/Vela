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

## Code intelligence: ripwire + ast-grep

全局 `~/.zcode/AGENTS.md` 已把两工具固化为所有项目的强制反射（接手任务先 `ripwire .` + `--for`，改完 `--edit-check` → `--quality-delta` → `--test-gate`），本仓库照办，命令细节见全局文件，此处不重复。两工具已在此仓库实测可用：ripwire 索引 315 文件 / 3528 符号，ast-grep `--lang swift` 正常出匹配。
