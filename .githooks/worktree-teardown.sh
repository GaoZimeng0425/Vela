#!/bin/sh
# 收尾固定步骤:结束从该 worktree 的 .build/ 里跑起来的残留进程 → 删依赖与构建产物。
# feat-done.sh 合并成功后、拆 worktree 之前调用:
#   sh .githooks/worktree-teardown.sh <worktree 路径>
# 不被 install.sh 复制,从源目录直接执行。
#
# 只按可执行文件路径认进程(lsof 的第一个 txt 项),不匹配命令行 —— 否则打开着
# 那个目录的编辑器、别的会话都会被误杀。
# 不碰 ~/.gradle、SwiftPM 全局缓存、主检出;不停 gradle 守护进程(别的 worktree 可能在用)。
set -e

dir=$(cd "$(dirname "$0")" && pwd -P)
if [ ! -f "$dir/limits.sh" ]; then
  echo "✋ 找不到 $dir/limits.sh — .githooks 版本不齐,不清理。" >&2
  exit 1
fi
. "$dir/limits.sh"

if [ -z "${1:-}" ] || ! wt=$(vela_worktree_path "$dir" "$1"); then
  echo "usage: sh .githooks/worktree-teardown.sh <worktree 路径>(本仓库的 worktree,不能是主检出)" >&2
  exit 1
fi

lsof_bin=$(command -v lsof || echo /usr/sbin/lsof)

# 输出可执行文件位于该 worktree .build/ 下的进程号。
leftover_pids() {
  # lsof 没查到东西时也返回非 0,只有超时才算没查成。
  lp_out=$(vela_limit "${VELA_LSOF_LIMIT:-60}" "lsof 查残留进程" "$lsof_bin" -n -P -w -a -d txt -F pn) || {
    [ $? != 124 ] || return 1
  }
  printf '%s\n' "$lp_out" | VELA_PREFIX="$wt/.build/" awk '
    /^p/ { pid = substr($0, 2); first = 1; next }
    /^n/ && first { first = 0; if (index(substr($0, 2), ENVIRON["VELA_PREFIX"]) == 1) print pid }'
}

if pids=$(leftover_pids); then
  if [ -n "$pids" ]; then
    echo "🔪 结束残留进程:" $pids
    for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
    sleep "${VELA_LIMIT_GRACE:-5}"
    for pid in $(leftover_pids); do kill -KILL "$pid" 2>/dev/null || true; done
  fi
else
  echo "⚠️  没查成残留进程 — 跳过结束进程,照常删产物" >&2
fi

rm -rf "$wt/.build" "$wt/android/.gradle" "$wt/android/build" "$wt/android/app/build"
echo "🧹 依赖与构建产物已清理"
