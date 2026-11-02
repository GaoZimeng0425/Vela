#!/bin/sh
# 把仓库里的 .claude/helpers/ 同步到 bun 全局装的 ruflo 版本,并经 develop 流程合并。
# 用法: scripts/sync-ruflo-helpers.sh        (在仓库任意位置跑均可;外部每日更新脚本在 bun 更新后调用)
#
# 背景:项目跟随最新版 ruflo(AGENTS.md「开发流程:Ruflo」)。bun 更新只换掉全局 CLI;
# 仓库里提交的 helpers 由 CLI 启动时的自刷新(@claude-flow/cli 的 helper-refresh)按签名清单
# 改写成包内版本 —— 在主检出发生就弄脏 develop。本脚本把这次改写挪进 feature worktree 提交:
#   1. 已提交的 .helpers-version 等于全局 CLI 版本 → 什么都不做
#   2. 前置检查(不满足就跳过,什么都不创建):主检出在 develop、不在合并/变基中途、helpers 以外
#      没有已跟踪的在途改动(否则 feat-done 会替在场会话 stash/pop)、全局版本高于已提交版本
#   3. git feat ruflo-<ver> → 在 worktree 里调用 CLI 自带的 autoRefreshHelpersIfStale 改写 helpers → 提交
#   4. 主检出的 helpers 若已被自刷新改成与该提交相同的内容,先还原(否则未跟踪的新 helper 会挡住合并);
#      内容不同就中止
#   5. git feat-done 合并进 develop;只改 helpers 不影响 Vela.app,用 VELA_HOOK_DEBUG=1 跳过自动构建
# 提交后、合并前失败(如合并被并发刷新挡住)可直接重跑:同版本的 feature/ruflo-<ver> 分支与 worktree 会被复用。
# 无人值守注意:PATH 里要有 node;.githooks 副本过期时 git feat/feat-done 会自动重装并中止当次,次日重跑即可。
# 退出码:0 已同步或无需同步;1 出错(需人工处理,信息见 stderr);2 本次跳过(条件不满足,下次再试)。
set -eu

die()  { echo "✋ $*" >&2; exit 1; }
skip() { echo "⏭  $*,本次跳过同步。" >&2; exit 2; }

main_wt=$(git -C "$(dirname "$0")" worktree list --porcelain | awk '/^worktree /{print $2; exit}')
[ -n "$main_wt" ] || die "找不到主检出。"
# rev-parse --git-path 返回相对主检出的路径,后续 [ -e ] 判断依赖当前目录在主检出
cd "$main_wt"
helpers_rel=.claude/helpers
# 自刷新的跨进程锁文件(未 gitignore);正常刷新完即删,残留时也不能提交或参与比对
no_lock=":(exclude)$helpers_rel/.helpers-refresh.lock"

cli_pkg="${BUN_INSTALL:-$HOME/.bun}/install/global/node_modules/@claude-flow/cli"
[ -f "$cli_pkg/package.json" ] || die "没找到 bun 全局的 @claude-flow/cli:$cli_pkg"
command -v node >/dev/null 2>&1 || die "PATH 上没有 node。"

cli_ver=$(node -p 'require(process.argv[1]).version' "$cli_pkg/package.json")
committed_ver=$(git -C "$main_wt" show "develop:$helpers_rel/.helpers-version" 2>/dev/null | tr -d '[:space:]')

if [ "$cli_ver" = "$committed_ver" ]; then
  echo "✅ helpers 已是 $cli_ver,无需同步。"
  leftover=$(git -C "$main_wt" branch --list 'feature/ruflo-[0-9]*')
  [ -z "$leftover" ] || echo "⚠️  有残留的同步分支:$leftover — 先 git worktree remove --force .worktree/<名>,再 git feat-gc(已合并)或 git branch -D(未合并)" >&2
  exit 0
fi

# ── 前置检查:不满足就什么都不创建 ──
branch_now=$(git -C "$main_wt" symbolic-ref --short HEAD 2>/dev/null || echo "")
[ "$branch_now" = "develop" ] || skip "主检出不在 develop(当前 ${branch_now:-detached HEAD})"
for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
  [ ! -e "$(git -C "$main_wt" rev-parse --git-path "$marker")" ] || skip "主检出正处在合并/变基中途($marker)"
done
others=$(git -C "$main_wt" diff --name-only HEAD -- . ":(exclude)$helpers_rel") || die "检查主检出改动失败。"
[ -z "$others" ] || skip "主检出 helpers 以外有在途改动(feat-done 会 stash 它们)"
if [ -n "$committed_ver" ]; then
  node -e '
    const { createRequire } = require("node:module");
    const [pkg, cli, committed] = process.argv.slice(1);
    const semver = createRequire(pkg + "/package.json")("semver");
    process.exit(semver.valid(cli) && semver.valid(committed) && semver.gt(cli, committed) ? 0 : 1);
  ' "$cli_pkg" "$cli_ver" "$committed_ver" \
    || die "全局 CLI $cli_ver 不高于已提交的 $committed_ver;自刷新只向前,不降级。检查 bun 全局装的 ruflo 版本。"
fi
echo "🔄 helpers ${committed_ver:-?} → $cli_ver"

name="ruflo-$cli_ver"
branch="feature/$name"
wt="$main_wt/.worktree/$name"

# ── 1. 建 worktree(重跑时复用)──
if git -C "$main_wt" show-ref --verify --quiet "refs/heads/$branch"; then
  [ -d "$wt" ] || die "分支 $branch 已存在但没有 worktree $wt;先 git branch -D $branch 再重跑。"
  echo "♻️  复用已有的 $branch"
else
  (cd "$main_wt" && git feat "$name") >/dev/null
fi

# ── 2. 在 worktree 里让 CLI 自刷新改写 helpers,然后提交 ──
if [ "$(git -C "$wt" show "HEAD:$helpers_rel/.helpers-version" 2>/dev/null | tr -d '[:space:]')" != "$cli_ver" ]; then
  # 只刷新项目目录(不带 alsoRefreshGlobal,不碰 ~/.claude/helpers);blocked = 签名校验失败或被 .LOCKED / RUFLO_HELPERS_LOCKED 挡住
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const [pkg, cwd] = process.argv.slice(1);
    const m = await import(pathToFileURL(pkg + "/dist/src/init/helper-refresh.js").href);
    const r = await m.autoRefreshHelpersIfStale(cwd);
    if (r.blocked) { console.error("helper 刷新被拒:" + r.blocked); process.exit(2); }
  ' "$cli_pkg" "$wt" || die "CLI 自刷新失败;清理: git worktree remove --force \"$wt\" && git branch -D $branch"

  git -C "$wt" add -A -- "$helpers_rel" "$no_lock"
  git -C "$wt" diff --cached --quiet \
    && die "自刷新没有改动任何文件;清理: git worktree remove --force \"$wt\" && git branch -D $branch"
  [ "$(tr -d '[:space:]' < "$wt/$helpers_rel/.helpers-version")" = "$cli_ver" ] \
    || die "刷新后 .helpers-version 不是 $cli_ver;worktree $wt 原样保留,请人工检查。"
  git -C "$wt" commit -q -m "chore: 同步 Ruflo helpers 到 $cli_ver" -m "由 scripts/sync-ruflo-helpers.sh 调用 CLI 自带的 helper 自刷新生成(${committed_ver:-?} → $cli_ver)。"
  echo "📝 已在 $branch 提交 helpers 改动"
fi

# ── 3. 主检出的 helpers 若已被自刷新改过:与要合并的提交内容一致才还原,否则中止 ──
# 与 worktree 的 HEAD 比(合并带走的是已提交内容),不与工作区文件比
same_as_commit() {  # $1 = 仓库相对路径
  if git -C "$wt" cat-file -e "HEAD:$1" 2>/dev/null; then
    [ -f "$main_wt/$1" ] && git -C "$wt" show "HEAD:$1" | cmp -s - "$main_wt/$1"
  else
    [ ! -e "$main_wt/$1" ]
  fi
}
dirty=$(git -C "$main_wt" -c core.quotePath=false ls-files -m -o --exclude-standard -- "$helpers_rel" "$no_lock")
if [ -n "$dirty" ]; then
  main_stamp=$(tr -d '[:space:]' < "$main_wt/$helpers_rel/.helpers-version" 2>/dev/null || echo "")
  # 等于已提交版本 = 版本号没动(手改或刷新到一半),交给下面逐文件比对报
  if [ -n "$main_stamp" ] && [ "$main_stamp" != "$cli_ver" ] && [ "$main_stamp" != "$committed_ver" ]; then
    die "主检出的 helpers 被另一个版本($main_stamp)的 ruflo CLI 刷新过(状态栏可能走 npx 或插件目录里的 CLI);处理后重跑(worktree $wt 保留)。"
  fi
  printf '%s\n' "$dirty" | while IFS= read -r f; do
    same_as_commit "$f" || { echo "✋ 主检出的 $f 与新版不同,不敢还原。" >&2; exit 1; }
  done || die "主检出 $helpers_rel 有非自刷新产生的改动;处理后重跑(worktree $wt 保留)。"
  untracked=$(git -C "$main_wt" -c core.quotePath=false ls-files -o --exclude-standard -- "$helpers_rel" "$no_lock")
  git -C "$main_wt" checkout -- "$helpers_rel"
  if [ -n "$untracked" ]; then
    printf '%s\n' "$untracked" | while IFS= read -r f; do rm -f "$main_wt/$f"; done
  fi
  echo "🧽 主检出 helpers 已还原(内容与新版一致,合并后回来)"
fi

# ── 4. 合并进 develop;helpers 不进 Vela.app,跳过 post-merge 的自动构建 ──
(cd "$main_wt" && VELA_HOOK_DEBUG=1 git feat-done "$name")
echo "✅ helpers 已同步到 $cli_ver 并合并进 develop"
