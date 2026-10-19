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
