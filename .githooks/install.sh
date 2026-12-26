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
# 先写临时文件再改名:feat-done 合并中途会触发重装,原地覆盖会让正在执行的 sh
# 从旧偏移量读到新内容。改名换了 inode,旧进程继续读旧文件。
put() {
  cp "$src/$1" "$2.tmp.$$"
  chmod +x "$2.tmp.$$"
  mv -f "$2.tmp.$$" "$2"
}
put pre-commit       "$hooks/pre-commit"
put pre-merge-commit "$hooks/pre-merge-commit"
put post-merge       "$hooks/post-merge"
put commit-msg       "$hooks/commit-msg"
put feat.sh          "$bin/feat.sh"
put feat-done.sh     "$bin/feat-done.sh"
put feat-gc.sh       "$bin/feat-gc.sh"
# freshness.sh 刻意不复制:副本在启动时 source 主检出源目录里的它,检查器自身永不过期。
# change-plan.sh(按改动路径分流门禁与部署)、limits.sh(时限)、worktree-setup.sh、
# worktree-teardown.sh、lint.sh、feat-test.sh、affected-tests.py、swift_graph.py、swift_index.py、
# queue.pl、queue-heavy.pl、queue-tools.pl、queue-front.sh(与 queue-bin/ 里指向它的链接)同样不复制,只从主检出读取。

git config alias.feat      "!sh \"$bin/feat.sh\""
git config alias.feat-done "!sh \"$bin/feat-done.sh\""
git config alias.feat-gc   "!sh \"$bin/feat-gc.sh\""
git config alias.feat-list "worktree list"
git config pull.ff only
git config branch.develop.rebase true
git config branch.develop.mergeoptions "--no-ff"
git config branch.main.mergeoptions "--no-ff"
# 用主检出里那份的绝对路径,比这次整理早的老分支也能用上。git 找不到这个文件时
# blame 会直接报错(主检出切到旧提交就会),所以加 :(optional)。
main_root=$(git worktree list --porcelain | sed -n 's/^worktree //p' | head -n 1)
git config blame.ignoreRevsFile ":(optional)$main_root/.git-blame-ignore-revs"
git config alias.feat-test "!sh \"$main_root/.githooks/feat-test.sh\""
# git 的 ! 别名在仓库根目录执行,先回到用户所在子目录。
git config alias.queue "!cd \"\${GIT_PREFIX:-.}\" && perl \"$main_root/.githooks/queue.pl\""

echo "✅ Vela git guards installed"
echo "   hooks   : $hooks/{pre-commit,pre-merge-commit,post-merge}"
echo "   aliases : git feat <name> | git feat-test | git feat-done <name> | git feat-gc | git feat-list | git queue"
echo "   config  : pull.ff=only · branch.develop.rebase=true · branch.develop.mergeoptions=--no-ff · branch.main.mergeoptions=--no-ff"
echo "   主检出常驻 develop:git checkout develop(所有提交走 feature worktree)"
