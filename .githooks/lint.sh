#!/bin/sh
# SwiftLint 门禁 — 被 pre-commit、feat-done.sh source(先 source limits.sh)。
# 同 limits.sh:本文件不被 install.sh 复制,从主检出的源目录读取。
# 规则在仓库根 .swiftlint.yml(只抓可能是真错的)。只查不改。
# 分支里没有 .swiftlint.yml(比 lint 早的老分支)就跳过 —— 绝不能退回默认规则。
# 逃生口:VELA_SKIP_LINT=1。

VELA_LINT_OLD_BRANCH="⏭  分支里没有 .swiftlint.yml(比 lint 门禁早)— 跳过 lint,先把 develop 合进分支"

# vela_lint <根目录> <-z 分隔的文件清单(相对根目录)>:清单为空直接通过。
# 必须在根目录跑且不传 --config,否则嵌套配置(Tests/.swiftlint.yml)失效;
# --force-exclude 让显式点名的文件也遵守 excluded。
vela_lint() {
  [ -s "$2" ] || return 0
  if vl_out=$(vela_limit "${VELA_LINT_LIMIT:-120}" "swiftlint" sh -c \
    'cd "$1" && xargs -0 swiftlint lint --strict --quiet --force-exclude <"$2"' sh "$1" "$2" 2>&1); then
    vl_rc=0
  else
    vl_rc=$?
    # 清单里全是 excluded 的文件(比如只重新生成了 proto)时 swiftlint 报错退出,不算违规。
    if [ -n "$vl_out" ] && ! printf '%s\n' "$vl_out" | grep -qv '^Error: No lintable files found'; then
      return 0
    fi
  fi
  [ -z "$vl_out" ] || printf '%s\n' "$vl_out"
  return "$vl_rc"
}

# vela_lint_staged <worktree>:pre-commit 用。查暂存区里的内容而不是工作区里的
# (部分暂存时两者不同):把要提交的 .swift 与各层配置导出到临时目录再查。
# 代价是多拷一遍本次提交的文件;白名单里都是单文件规则,看不到别的文件不影响结果。
# 在子 shell 里跑,临时目录随子 shell 退出删掉。
vela_lint_staged() (
  if [ "${VELA_SKIP_LINT:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_LINT=1 — 跳过 lint" >&2
    exit 0
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  tmp=$(cd "$tmp" && pwd -P)
  git -C "$1" diff --cached --name-only -z -M --diff-filter=AMRC -- '*.swift' >"$tmp/list" || exit 1
  [ -s "$tmp/list" ] || exit 0
  if ! git -C "$1" cat-file -e :.swiftlint.yml 2>/dev/null; then
    echo "$VELA_LINT_OLD_BRANCH" >&2
    exit 0
  fi
  if ! command -v swiftlint >/dev/null 2>&1; then
    echo "⚠️  没装 swiftlint — 本次提交不查(收尾时会要求装:brew install swiftlint)" >&2
    exit 0
  fi
  mkdir "$tmp/tree" &&
    git -C "$1" ls-files -z -- ':(glob)**/.swiftlint.yml' >"$tmp/configs" &&
    cat "$tmp/configs" "$tmp/list" | git -C "$1" checkout-index --prefix="$tmp/tree/" -z --stdin || exit 1
  rc=0
  vela_lint "$tmp/tree" "$tmp/list" >"$tmp/out" 2>&1 || rc=$?
  # 报告里的临时路径换回仓库内的相对路径
  VELA_PREFIX="$tmp/tree/" perl -pe 's/\Q$ENV{VELA_PREFIX}\E//g' "$tmp/out" >&2
  if [ "$rc" != 0 ]; then
    echo "" >&2
    echo "✋ swiftlint 没过(查的是暂存区内容)— 改完 git add 再提交;应急:VELA_SKIP_LINT=1 git commit …" >&2
    exit 1
  fi
)

# vela_lint_branch <worktree> <base>:feat-done 用。分支改过 .swift 就查改过的那些;
# 改过 lint 配置就查全部。没装 swiftlint 算没过。
vela_lint_branch() (
  if [ "${VELA_SKIP_LINT:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_LINT=1 — 跳过 lint" >&2
    exit 0
  fi
  list=$(mktemp "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -f "$list"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  configs=$(git -C "$1" diff --no-renames --name-only "$2...HEAD" -- ':(glob)**/.swiftlint.yml') || exit 1
  if [ -n "$configs" ]; then
    git -C "$1" ls-files -z -- '*.swift' >"$list" || exit 1
  else
    git -C "$1" diff --name-only -z -M --diff-filter=AMRC "$2...HEAD" -- '*.swift' >"$list" || exit 1
  fi
  [ -s "$list" ] || exit 0
  if ! git -C "$1" cat-file -e HEAD:.swiftlint.yml 2>/dev/null; then
    echo "$VELA_LINT_OLD_BRANCH" >&2
    exit 0
  fi
  if ! command -v swiftlint >/dev/null 2>&1; then
    echo "✋ 没装 swiftlint — 先装:brew install swiftlint" >&2
    exit 1
  fi
  echo "🔎 swiftlint…"
  vela_lint "$1" "$list"
)
