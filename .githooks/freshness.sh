#!/bin/sh
# 已安装副本 vs 源文件一致性自检 — 被 feat.sh / feat-done.sh / pre-commit 的
# **已安装副本** source。本文件自身不被 install.sh 复制,始终从主检出的源目录
# 读取,所以检查逻辑永远是最新的(不会出现「检查器自己过期」的递归问题)。
#
# 背景(install.sh 把 .githooks/ 下的 hooks 与 feat 脚本 cp 进共享 .git 目录,
# git feat / feat-done 跑的是那份副本。源改了不重装 = 静默跑旧代码,排障时会
# 盯着一份根本没在执行的源文件。「改了要重跑 install.sh」原本只是注释里的一句
# 提醒 — 这里把它变成机制。)
#
# 行为:发现任一副本与源不一致 → 自动重装(sh .githooks/install.sh)→ 原地换成新副本、
# 带原来的参数从头再跑,不用人重敲。换过一次还对不上就返回 1,调用方中止。
# 不能重装完就中止:feat-done 合并「改了钩子自己」的分支时,新的源在合并途中落进主检出,
# commit-msg 这时才发现自己旧了,一中止合并就停在半路(2026-12-31 遇到)。
# 自愈三约束:出声(stderr 全程可见)、有界(只装一次)、只修环境不修代码。
#
# 用法(调用方;放在脚本开头、还没动任何东西的地方,因为可能从头再跑):
#   . "$main_wt/.githooks/freshness.sh"
#   vela_check_fresh "$main_wt" rerun "$@" || exit 1
# 不带 rerun 的是这条规矩之前装的旧副本:拿不到它的参数,只能重装后返回 1 请人重敲。
vela_check_fresh() {
  # 显式逃生口:在 worktree 里开发 hooks 自身时,主检出的源还是旧的,自检会把副本
  # "修正"回旧版 — 这时按需跳过(与 VELA_SKIP_TESTS 同款约定,用完即撤)。
  if [ "${VELA_SKIP_FRESHNESS:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_FRESHNESS=1 — 跳过已安装副本自检" >&2
    return 0
  fi
  vf_root="$1"
  vf_src="$vf_root/.githooks"
  vf_common=$(git -C "$vf_root" rev-parse --git-common-dir)
  case "$vf_common" in /*) ;; *) vf_common="$vf_root/$vf_common" ;; esac

  vf_stale=""
  for vf_pair in \
      "pre-commit:hooks/pre-commit" \
      "pre-merge-commit:hooks/pre-merge-commit" \
      "post-merge:hooks/post-merge" \
      "commit-msg:hooks/commit-msg" \
      "feat.sh:vela-bin/feat.sh" \
      "feat-done.sh:vela-bin/feat-done.sh" \
      "feat-gc.sh:vela-bin/feat-gc.sh"; do
    vf_s="$vf_src/${vf_pair%%:*}"
    vf_d="$vf_common/${vf_pair#*:}"
    [ -f "$vf_s" ] || continue   # 源里没有的(基于旧 develop)不算过期
    if [ ! -f "$vf_d" ] || ! cmp -s "$vf_s" "$vf_d"; then
      vf_stale="$vf_stale ${vf_pair%%:*}"
    fi
  done
  if [ -z "$vf_stale" ]; then
    unset VELA_FRESH_RERUN # 只管这一次;里面再调起的钩子各自算
    return 0
  fi

  echo "" >&2
  echo "✋ .githooks 源与已安装副本不一致:$vf_stale" >&2
  if [ "${VELA_FRESH_RERUN:-0}" = "1" ]; then
    echo "   ❌ 重装之后还是不一致,中止 — 手动看: sh \"$vf_src/install.sh\"" >&2
    return 1
  fi
  echo "   正在重新安装(sh .githooks/install.sh)…" >&2
  if sh "$vf_src/install.sh" >/dev/null 2>&1; then
    if [ "${2:-}" = "rerun" ]; then
      echo "   ✅ 已重装,换成新副本接着跑。" >&2
      echo "" >&2
      shift 2
      VELA_FRESH_RERUN=1 exec sh "$0" "$@"
    fi
    echo "   ✅ 已重装。本次命令用的是旧副本,已中止 — 请重新执行刚才的命令。" >&2
  else
    echo "   ❌ 自动重装失败 — 手动执行: sh \"$vf_src/install.sh\"" >&2
  fi
  echo "" >&2
  return 1
}
