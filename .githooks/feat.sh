#!/bin/sh
# git feat <name> — start a feature in its own worktree.
# Pulls latest first: if local develop is purely behind origin/develop, fast-
# forwards the primary checkout's develop (--autostash shields any in-flight
# dirty files), then creates feature/<name> off the refreshed develop in a
# worktree nested inside the primary checkout at .worktree/<name> (the folder
# is git-ignored). Vela 目前无远端时整段拉取自动跳过,直接基于本地 develop 开工。
set -e

name="$1"
if [ -z "$name" ]; then
  echo "usage: git feat <name>" >&2
  exit 1
fi

main_wt=$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')

# 已安装副本过期自检(见 .githooks/freshness.sh):不一致则自动重装,换成新副本接着跑
if [ -f "$main_wt/.githooks/freshness.sh" ]; then
  . "$main_wt/.githooks/freshness.sh"
  vela_check_fresh "$main_wt" rerun "$@" || exit 1
fi

# 时限函数从主检出读(见 limits.sh)。缺了说明主检出的 .githooks 是旧版本:出声,照常开工。
if [ -f "$main_wt/.githooks/limits.sh" ]; then
  . "$main_wt/.githooks/limits.sh"
else
  echo "⚠️  找不到 $main_wt/.githooks/limits.sh(主检出基于旧版本)— 本次命令没有时限保护" >&2
  vela_limit() { shift 2; "$@"; }
fi

wt="$main_wt/.worktree/$name"
branch="feature/$name"

if git -C "$main_wt" show-ref --verify --quiet "refs/heads/$branch"; then
  echo "✋ 分支 $branch 已存在。" >&2
  exit 1
fi

if ! git -C "$main_wt" show-ref --verify --quiet refs/heads/develop; then
  echo "✋ 本地没有 develop 分支。" >&2
  exit 1
fi

# ── 开工先拉最新:落后且未分叉 → 快进主检出的 develop,用最新代码建 worktree ──
# stderr 不整个丢掉:超时那句「停在哪」要看得见。没有远端是常态,所以先判一下。
if git -C "$main_wt" remote get-url origin >/dev/null 2>&1; then
  vela_limit "${VELA_FETCH_LIMIT:-60}" "git fetch origin develop" \
    git -C "$main_wt" fetch origin develop --quiet ||
    echo "⚠️  拉取 origin/develop 没成 — 按本地已知状态开工" >&2
fi
if git -C "$main_wt" show-ref --verify --quiet refs/remotes/origin/develop; then
  behind=$(git -C "$main_wt" rev-list --count develop..origin/develop 2>/dev/null || echo 0)
  ahead=$(git -C "$main_wt" rev-list --count origin/develop..develop 2>/dev/null || echo 0)
  if [ "${behind:-0}" -gt 0 ] && [ "${ahead:-0}" -eq 0 ]; then
    main_branch=$(git -C "$main_wt" symbolic-ref --short HEAD 2>/dev/null || echo "")
    if [ "$main_branch" = "develop" ]; then
      echo "⬇️  develop 落后 origin/develop $behind 个提交 — 快进拉取(--autostash 保护在途改动)"
      stashes_before=$(git -C "$main_wt" stash list | wc -l | tr -d ' ')
      if ! git -C "$main_wt" merge --ff-only --autostash origin/develop; then
        echo "" >&2
        echo "✋ 拉取失败 — 不在最新代码上开工,已中止(未创建任何东西)。" >&2
        echo "   先处理主检出报出的冲突/脏改动,再重试 git feat $name。" >&2
        exit 1
      fi
      stashes_after=$(git -C "$main_wt" stash list | wc -l | tr -d ' ')
      if [ "$stashes_after" -gt "$stashes_before" ]; then
        echo "⚠️  autostash 恢复冲突 — 改动已以冲突标记(<<<<<<<)写进工作区,另有一份完整副本在 stash@{0}。" >&2
        echo "    恢复路径:解决文件里的冲突标记并 git add,然后 git -C \"$main_wt\" stash drop 丢弃已物化的副本。" >&2
        echo "    (此状态下 git stash pop 会因 needs merge 报错,别走那条路)" >&2
      fi
    else
      echo "⚠️  develop 落后 origin/develop $behind 个提交,但主检出当前在 ${main_branch:-(detached HEAD)} — 跳过拉取" >&2
    fi
  elif [ "${behind:-0}" -gt 0 ] && [ "${ahead:-0}" -gt 0 ]; then
    echo "⚠️  本地 develop 与 origin/develop 分叉(领先 $ahead / 落后 $behind)— 基于本地 develop 开工(本机 develop 是构建部署源),记得稍后同步。" >&2
  fi
fi

git -C "$main_wt" worktree add -b "$branch" "$wt" develop

# ── 开工固定步骤(装依赖)。失败不算开工失败:worktree 留着,重跑即可 ──
if [ ! -f "$main_wt/.githooks/worktree-setup.sh" ]; then
  echo "⚠️  找不到 $main_wt/.githooks/worktree-setup.sh(主检出基于旧版本)— 依赖没装" >&2
elif ! sh "$main_wt/.githooks/worktree-setup.sh" "$wt"; then
  echo "" >&2
  echo "⚠️⚠️  依赖没装好,worktree 已保留。重跑:" >&2
  echo "      sh \"$main_wt/.githooks/worktree-setup.sh\" \"$wt\"" >&2
fi
echo ""
echo "✅ $branch  @  $wt   (off develop $(git -C "$main_wt" rev-parse --short develop))"
echo "   下一步:  cd \"$wt\""
echo "   完成后:  git feat-done $name"
