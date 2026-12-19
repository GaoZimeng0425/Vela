#!/bin/sh
# One-time per-clone setup for Vela git guards + worktree workflow.
# Run from anywhere inside the repo:  sh .githooks/install.sh
#
# Copies hooks/scripts OUT of the working tree into the shared .git dir so they
# stay active on every branch and every worktree (independent of what is checked
# out). Re-run after editing anything under .githooks/.
set -e

root=$(git rev-parse --show-toplevel)
common=$(git rev-parse --git-common-dir)
case "$common" in /*) ;; *) common="$root/$common" ;; esac

hooks="$common/hooks"
bin="$common/vela-bin"
src="$root/.githooks"

mkdir -p "$hooks" "$bin"
cp "$src/pre-commit"       "$hooks/pre-commit"
cp "$src/pre-merge-commit" "$hooks/pre-merge-commit"
cp "$src/post-merge"       "$hooks/post-merge"
cp "$src/commit-msg"       "$hooks/commit-msg"
cp "$src/feat.sh"          "$bin/feat.sh"
cp "$src/feat-done.sh"     "$bin/feat-done.sh"
cp "$src/feat-gc.sh"       "$bin/feat-gc.sh"
chmod +x "$hooks/pre-commit" "$hooks/pre-merge-commit" "$hooks/post-merge" "$hooks/commit-msg" "$bin/feat.sh" "$bin/feat-done.sh" "$bin/feat-gc.sh"
# freshness.sh 刻意不复制:副本在启动时 source 主检出源目录里的它,检查器自身永不过期。
# change-plan.sh(按改动路径分流门禁与部署)同样不复制,只从主检出读取。

git config alias.feat      "!sh \"$bin/feat.sh\""
git config alias.feat-done "!sh \"$bin/feat-done.sh\""
git config alias.feat-gc   "!sh \"$bin/feat-gc.sh\""
git config alias.feat-list "worktree list"
git config pull.ff only
git config branch.develop.rebase true
git config branch.develop.mergeoptions "--no-ff"
git config branch.main.mergeoptions "--no-ff"

echo "✅ Vela git guards installed"
echo "   hooks   : $hooks/{pre-commit,pre-merge-commit,post-merge}"
echo "   aliases : git feat <name> | git feat-done <name> | git feat-gc | git feat-list"
echo "   config  : pull.ff=only · branch.develop.rebase=true · branch.develop.mergeoptions=--no-ff · branch.main.mergeoptions=--no-ff"
echo "   主检出常驻 develop:git checkout develop(所有提交走 feature worktree)"
