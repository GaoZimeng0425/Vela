#!/bin/sh
# Swift 门禁(SwiftLint + SwiftFormat)— 被 pre-commit、feat-done.sh source(先 source
# limits.sh)。同 limits.sh:本文件不被 install.sh 复制,从主检出的源目录读取。
# 规则:.swiftlint.yml 只抓可能是真错的;.swiftformat 只管排版。只查不改。
# 分支里没有某个工具的配置文件(比这道门禁早的老分支)就跳过那个工具 —— 绝不能
# 退回默认规则。逃生口:VELA_SKIP_LINT=1(两个工具一起跳)。

vela_lint_config() {
  case "$1" in swiftlint) echo .swiftlint.yml ;; *) echo .swiftformat ;; esac
}

vela_lint_old_branch() {
  echo "⏭  分支里没有 $(vela_lint_config "$1")(比这道门禁早)— 跳过 $1,先把 develop 合进分支" >&2
}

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

# vela_format <根目录> <-z 清单>:只检查(--lint)。excluded 的文件点名传入也会跳过。
# 不过时附一条能直接复制的修复命令(路径相对仓库根)。
vela_format() {
  [ -s "$2" ] || return 0
  vf_dir=$(cd "$1" && pwd -P) || return 1
  if vf_out=$(vela_limit "${VELA_LINT_LIMIT:-120}" "swiftformat" sh -c \
    'cd "$1" && xargs -0 swiftformat --lint <"$2"' sh "$vf_dir" "$2" 2>&1); then
    return 0
  else
    vf_rc=$?
  fi
  # 不能用 --quiet(连违规位置一起吞掉),这里只留带行号的行;一条都没有(超时、
  # 工具本身报错)就原样打出来。
  # macOS 的 /var 是 /private/var 的链接,swiftformat 报的是不带 /private 的那种,两种都剥。
  printf '%s\n' "$vf_out" | VELA_PREFIX="${vf_dir#/private}/" perl -ne '
    s/(?:\/private)?\Q$ENV{VELA_PREFIX}\E//g;
    push @all, $_;
    if (/^(.+?\.swift):\d+:\d+: /) { (my $q = $1) =~ s/\x27/\x27\\\x27\x27/g; $files{"\x27$q\x27"} = 1; print }
    END {
      if (%files) { print "\n   修复: swiftformat ", join(" ", sort keys %files), "\n   然后 git add 这些文件\n" }
      else { print @all }
    }'
  return "$vf_rc"
}

# vela_lint_staged <worktree>:pre-commit 用。查暂存区里的内容而不是工作区里的
# (部分暂存时两者不同):把要提交的 .swift 与配置导出到临时目录再查。
# 代价是多拷一遍本次提交的文件;白名单里都是单文件规则,看不到别的文件不影响结果。
# 在子 shell 里跑,临时目录随子 shell 退出删掉。
vela_lint_staged() (
  if [ "${VELA_SKIP_LINT:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_LINT=1 — 跳过 lint 与格式检查" >&2
    exit 0
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  tmp=$(cd "$tmp" && pwd -P)
  git -C "$1" diff --cached --name-only -z -M --diff-filter=AMRC -- '*.swift' >"$tmp/list" || exit 1
  [ -s "$tmp/list" ] || exit 0
  mkdir "$tmp/tree" &&
    git -C "$1" ls-files -z -- ':(glob)**/.swiftlint.yml' .swiftformat >"$tmp/configs" &&
    cat "$tmp/configs" "$tmp/list" | git -C "$1" checkout-index --prefix="$tmp/tree/" -z --stdin || exit 1
  failed=""
  for tool in swiftlint swiftformat; do
    if ! git -C "$1" cat-file -e ":$(vela_lint_config "$tool")" 2>/dev/null; then
      vela_lint_old_branch "$tool"
    elif ! command -v "$tool" >/dev/null 2>&1; then
      echo "⚠️  没装 $tool — 本次提交不查(收尾时会要求装:brew install $tool)" >&2
    elif [ "$tool" = swiftlint ]; then
      rc=0
      vela_lint "$tmp/tree" "$tmp/list" >"$tmp/out" 2>&1 || rc=$?
      # 报告里的临时路径换回仓库内的相对路径
      VELA_PREFIX="$tmp/tree/" perl -pe 's/\Q$ENV{VELA_PREFIX}\E//g' "$tmp/out" >&2
      [ "$rc" = 0 ] || failed="$failed $tool"
    else
      vela_format "$tmp/tree" "$tmp/list" >&2 || failed="$failed $tool"
    fi
  done
  if [ -n "$failed" ]; then
    echo "" >&2
    echo "✋$failed 没过(查的是暂存区内容)— 改完 git add 再提交;应急:VELA_SKIP_LINT=1 git commit …" >&2
    exit 1
  fi
)

# vela_lint_branch <worktree> <base>:feat-done 用。分支改过 .swift 就查改过的那些;
# 改过某个工具的配置,那个工具就查全部。该查而没装工具算没过。
vela_lint_branch() (
  if [ "${VELA_SKIP_LINT:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_LINT=1 — 跳过 lint 与格式检查" >&2
    exit 0
  fi
  list=$(mktemp "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -f "$list"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  failed=0
  for tool in swiftlint swiftformat; do
    config=$(vela_lint_config "$tool")
    changed=$(git -C "$1" diff --no-renames --name-only "$2...HEAD" -- ":(glob)**/$config") || exit 1
    if [ -n "$changed" ]; then
      git -C "$1" ls-files -z -- '*.swift' >"$list" || exit 1
    else
      git -C "$1" diff --name-only -z -M --diff-filter=AMRC "$2...HEAD" -- '*.swift' >"$list" || exit 1
    fi
    [ -s "$list" ] || continue
    if ! git -C "$1" cat-file -e "HEAD:$config" 2>/dev/null; then
      vela_lint_old_branch "$tool"
    elif ! command -v "$tool" >/dev/null 2>&1; then
      echo "✋ 没装 $tool — 先装:brew install $tool" >&2
      failed=1
    else
      echo "🔎 $tool…"
      if [ "$tool" = swiftlint ]; then
        vela_lint "$1" "$list" || failed=1
      else
        vela_format "$1" "$list" || failed=1
      fi
    fi
  done
  exit "$failed"
)
