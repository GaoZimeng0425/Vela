#!/bin/sh
# git feat-test — 只跑这次改动牵连到的 Swift 测试。写代码时用它,git feat-done 的测试门禁也是它。
#
# 用法(在 worktree 里跑):
#   git feat-test          编译 → 找出牵连到的测试 → 跑
#   git feat-test --list   只列出会跑哪些,不跑
#   git feat-test --all    全部跑(也可以 VELA_FULL_TESTS=1 git feat-done <name>)
# 门禁另传 --worktree <路径> --base <提交>。改动 = 相对 base(默认与 develop 的分叉点),连同没提交的。
#
# 怎么找:见 affected-tests.py 文件头。找不准就全部跑,并说明为什么:动了 Package.resolved(依赖版本变了)、
# 编译索引缺失或比源码旧、Xcode 里要用的零件找不到、挑出来的一条都对不上。动 Package.swift 不算,改动不牵连任何测试时不跑。
#
# 为什么不用 swift test --filter:它每次都要重读全部依赖的配置、挨个启动二十多个测试模块,
# 一条测试不跑也要十几秒(2026-12-24 实测 12~26 秒);直接启动挑中的那几个只要零点几秒。
# 启动方式与 swift test 自己用的一样(Xcode 自带的 swiftpm-testing-helper)。
#
# 时限:编译与全部跑各 VELA_SWIFT_TEST_LIMIT 秒(默认 2700),找测试 120 秒,每个模块 900 秒;到点停下并说明停在哪。
# 开跑前排全机的重活队(queue.pl);排队时间不算在上面这些时限里。
# 每次跑完往 worktree 的 .build/test-summary.log 追加几行:挑中多少条、几个模块,或改成全部跑的原因,以及通过没通过
# (2026-12-30 加:此前不记,事后查不出哪次跑了全量)。
# 不被 install.sh 复制,从主检出的源目录直接执行。Android 的测试不归它管。
set -u

dir=$(cd "$(dirname "$0")" && pwd -P)
. "$dir/limits.sh" || exit 1

wt=""
base=""
mode=run
[ "${VELA_FULL_TESTS:-0}" = 1 ] && mode=all
while [ $# -gt 0 ]; do
  case "$1" in
    --worktree) wt=${2:-}; shift ;;
    --base) base=${2:-}; shift ;;
    --all) mode=all ;;
    --list) mode=list ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
  esac
  shift
done
[ -n "$wt" ] || wt=$(git rev-parse --show-toplevel) || exit 1
cd "$wt" || exit 1
[ -n "$base" ] || base=$(git merge-base develop HEAD) || { echo "✋ 找不到与 develop 的分叉点。" >&2; exit 1; }

# 编译与测试要排队(queue.pl):没占着位置就整个重进一次。
if ! vela_queued && [ -f "$dir/queue.pl" ]; then
  set -- --worktree "$wt" --base "$base"
  [ "$mode" = run ] || set -- "$@" "--$mode"
  exec perl "$dir/queue.pl" --limit 7200 --label "git feat-test" sh "$dir/feat-test.sh" "$@"
fi

limit=${VELA_SWIFT_TEST_LIMIT:-2700}
tmp=$(vela_mktemp "$wt" vela-feat-test -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# 记一行摘要,事后能查出每次挑了几条、为什么全部跑
note() {
  printf '%s\t%s\n' "$(date '+%F %T')" "$*" >>.build/test-summary.log
}

run_all() {
  [ -z "${1:-}" ] || echo "🧪 跑全部 Swift 测试:$1"
  [ "$mode" != list ] || exit 0
  [ -z "${1:-}" ] || note "全部跑:$1"
  vela_limit "$limit" "swift test" swift test --skip-build --quiet
  rc=$?
  note "结果 $([ "$rc" = 0 ] && echo 通过 || echo "没过(退出码 $rc)")"
  exit $rc
}

vela_limit "$limit" "swift build(含测试)" swift build --build-tests --quiet || {
  echo "❌ 编译没过。" >&2
  exit 1
}
[ "$mode" != all ] || run_all "指定了全部跑"

vela_limit 120 "找牵连到的测试" /usr/bin/python3 -I "$dir/affected-tests.py" "$wt" "$base" "$tmp/chosen" "$tmp/changed" 2>"$tmp/why" ||
  run_all "$(tail -n 1 "$tmp/why")"
# 确实不牵连任何测试(比如只改了 Package.swift 的一条设置):不跑。和下面「挑出来一条都对不上」的全部跑不是一回事
if [ ! -s "$tmp/chosen" ] && grep -q '^改动不牵连任何测试$' "$tmp/why"; then
  echo "🧪 改动不牵连任何测试,不跑"
  [ "$mode" != list ] || exit 0
  note "改动不牵连任何测试,不跑"
  exit 0
fi

developer=$(xcode-select -p)
helper="$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
platform="$developer/Platforms/MacOSX.platform/Developer"
products=""
for candidate in .build/out/Products/Debug .build/debug; do
  if [ -z "$products" ] && ls -d "$candidate"/*.xctest >/dev/null 2>&1; then products="$wt/$candidate"; fi
done
[ -x "$helper" ] && [ -n "$products" ] || run_all "找不到启动测试模块要用的零件"

# 变量放在 env 里给:经过 perl、sh 这些系统程序时,DYLD_ 开头的会被系统抹掉。
# VELA_CHANGED_FILES:改了哪些文件(一行一个),逐个文件查规矩的测试据此只查改过的。
# launch <时限> <模块> <给测试模块的参数…>
launch() {
  la_limit=$1
  la_module=$2
  shift 2
  la_binary="$products/$la_module.xctest/Contents/MacOS/$la_module"
  vela_limit "$la_limit" "$la_module" env NO_COLOR=1 VELA_CHANGED_FILES="$(cat "$tmp/changed")" \
    DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks:$platform/Library/PrivateFrameworks" \
    DYLD_LIBRARY_PATH="$platform/usr/lib" \
    "$helper" --test-bundle-path "$la_binary" "$@" "$la_binary" --testing-library swift-testing
}

# 先对一遍:挑出来的里面混着不是测试的辅助函数,以测试模块自己报的清单为准。
: >"$tmp/plan"
total=0
while IFS="$(printf '\t')" read -r kind module filter; do
  if [ "$kind" = xctest ]; then
    printf '%s\t%s\t%s\t%s\n' "$kind" "$module" "$filter" - >>"$tmp/plan"
    [ "$mode" != list ] || printf '%s\n' "$filter" | tr ',' '\n' | sed "s/^/$module./"
    total=$((total + 1))
    continue
  fi
  launch 60 "$module" --list-tests >"$tmp/all" 2>"$tmp/err" || run_all "$module 报不出测试清单"
  printf '%s\n' "$filter" >"$tmp/filter"
  grep -E -f "$tmp/filter" "$tmp/all" >"$tmp/hit" || continue
  [ "$mode" != list ] || cat "$tmp/hit"
  count=$(($(wc -l <"$tmp/hit")))
  total=$((total + count))
  printf '%s\t%s\t%s\t%s\n' "$kind" "$module" "$filter" "$count" >>"$tmp/plan"
done <"$tmp/chosen"
[ "$total" -gt 0 ] || run_all "挑出来的一条都对不上"
modules=$(cut -f 2 "$tmp/plan" | sort -u | wc -l | tr -d ' ')
echo "🧪 改动牵连到 $total 条测试,在 $modules 个模块里"
[ "$mode" != list ] || exit 0
note "挑中 $total 条测试,$modules 个模块"

failed=0
rm -f .build/feat-test-*.log
while IFS="$(printf '\t')" read -r kind module filter count; do
  if [ "$kind" = xctest ]; then
    vela_limit 900 "$module" xcrun xctest -XCTest "$filter" "$products/$module.xctest" >"$tmp/log" 2>&1
  else
    launch 900 "$module" --filter "$filter" >"$tmp/log" 2>&1
  fi
  rc=$?
  result=$(grep -E 'Test run with|Executed [0-9]+ test' "$tmp/log" | tail -n 1 | sed 's/^[^A-Za-z]*//')
  ran=$(printf '%s\n' "$result" | sed -nE 's/^(Test run with|Executed) ([0-9]+).*/\2/p')
  if [ "$rc" = 0 ] && [ "${ran:-0}" -gt 0 ] && { [ "$count" = - ] || [ "$ran" = "$count" ]; }; then
    echo "   $module:$result"
  elif [ "$rc" = 0 ]; then
    failed=1
    echo "❌ $module 该跑 $count 条,实际跑了 ${ran:-0} 条 — 挑的和跑的对不上,改用 git feat-test --all" >&2
  else
    failed=1
    # 先说是哪几条、错在哪,再给日志的结尾:超时、崩溃的话在那里
    echo "❌ $module 没过(退出码 $rc),完整输出在 $wt/.build/feat-test-$module.log" >&2
    cat "$tmp/log" >>".build/feat-test-$module.log"
    grep -E -A 5 'recorded an issue|: error: ' "$tmp/log" >"$tmp/issues"
    head -n 80 "$tmp/issues" | cut -c 1-400 >&2
    [ "$(wc -l <"$tmp/issues")" -le 80 ] ||
      echo "   …共 $(grep -cE 'recorded an issue|: error: ' "$tmp/log") 处,后面的看完整输出" >&2
    ending=40
    [ ! -s "$tmp/issues" ] || ending=8
    echo "   —— 日志结尾 ——" >&2
    tail -n "$ending" "$tmp/log" | cut -c 1-400 >&2
  fi
done <"$tmp/plan"
[ "$failed" = 0 ] && note "结果 通过" || note "结果 没过(完整输出在 .build/feat-test-<模块>.log)"
exit "$failed"
