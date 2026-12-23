#!/bin/sh
# lint 门禁(lint.sh、pre-commit、feat-done)的用例。由 worktree-scripts-test.sh source,
# 共用它的临时目录、总时限与 check 函数,不单独跑。用假的 swiftlint:含 BADLINT 的文件算违规。

mkdir -p "$T/lintbin"
export LINT_LOG="$T/lint.log" VELA_LINT_LIMIT=10
cat >"$T/lintbin/swiftlint" <<'FAKE'
#!/bin/sh
rc=0
[ ! -f Tests/.swiftlint.yml ] || echo "nested-config" >>"$LINT_LOG"
if [ "${FAKE_LINT:-}" = nofiles ]; then echo "Error: No lintable files found at paths: 'x.swift'" >&2; exit 1; fi
for f; do
  case "$f" in *.swift) ;; *) continue ;; esac
  echo "file=$f" >>"$LINT_LOG"
  [ -f "$f" ] || { echo "missing $f"; rc=2; continue; }
  if grep -q BADLINT "$f"; then echo "$PWD/$f:1:1: error: bad"; rc=2; fi
done
exit $rc
FAKE
chmod +x "$T/lintbin/swiftlint"
OLD_PATH=$PATH
NO_LINT_PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH="$T/lintbin:$PATH"

L="$T/lint"
make_repo "$L" "$T/lint-origin.git"
# 老分支:从还没有 .swiftlint.yml 的 develop 拉出来
add_wt "$L" old
mkdir -p "$L/Tests" "$L/Sources"
echo 'only_rules: [force_cast]' >"$L/.swiftlint.yml"
echo 'disabled_rules: [force_cast]' >"$L/Tests/.swiftlint.yml"
echo 'let a = 1' >"$L/Sources/A.swift"
echo 'let legacy = BADLINT' >"$L/Sources/Legacy.swift"
git -C "$L" add -A && git -C "$L" commit -q --no-verify -m lint-config || exit 2
add_wt "$L" n1
N="$L/.worktree/n1"
commit_in() { run git -C "$1" commit -qm "$2"; }
linted() { grep -qxF -- "file=$1" "$LINT_LOG"; }
lint_done() { (cd "$L" && VELA_SKIP_PUSH=1 git feat-done "$@"); }

begin "lint: 违规时拦提交,路径含空格,临时路径换回相对路径" "$L"
: >"$LINT_LOG"
mkdir -p "$N/Sources/a b"
echo BADLINT >"$N/Sources/a b/c d.swift"
git -C "$N" add -A
commit_in "$N" bad
check "应拦下" [ "$rc" != 0 ]
check "没查到带空格的文件" linted "Sources/a b/c d.swift"
check "嵌套配置没导出" grep -qx nested-config "$LINT_LOG"
check "报告没换回相对路径" grep -q '^Sources/a b/c d.swift:1' "$T/out"
refute "查了没改的存量文件" linted Sources/Legacy.swift

begin "lint: 部分暂存时查暂存内容" "$L"
echo 'let ok = 1' >"$N/Sources/a b/c d.swift" # 工作区干净,暂存区仍违规
commit_in "$N" bad-staged
check "暂存内容违规应拦下" [ "$rc" != 0 ]
git -C "$N" add -A
echo BADLINT >"$N/Sources/a b/c d.swift" # 暂存区干净,工作区违规
commit_in "$N" good-staged
check "暂存内容干净应放行" [ "$rc" = 0 ]
git -C "$N" checkout -q -- .

begin "lint: 删除的文件不查;全被 excluded 时放行" "$L"
: >"$LINT_LOG"
git -C "$N" rm -q Sources/A.swift
commit_in "$N" delete
check "删除应放行" [ "$rc" = 0 ]
refute "不该跑 lint" [ -s "$LINT_LOG" ]
echo 'let x = 1' >"$N/Sources/x.swift"
git -C "$N" add -A
run env FAKE_LINT=nofiles git -C "$N" commit -qm excluded
check "应放行" [ "$rc" = 0 ]

begin "lint: 没装 swiftlint 时提交放行、收尾中止" "$L"
echo BADLINT >"$N/Sources/n.swift"
git -C "$N" add -A
run env PATH="$NO_LINT_PATH" git -C "$N" commit -qm nolint
check "提交应放行" [ "$rc" = 0 ]
check "没提示" has "没装 swiftlint"
run env PATH="$NO_LINT_PATH" sh -c 'cd "$1" && git feat-done n1' x "$L"
check "收尾应中止" [ "$rc" != 0 ]
check "没给安装命令" has "brew install swiftlint"
check "worktree 没了" [ -d "$N" ]

begin "lint: 收尾查分支改过的文件,违规中止;跳测试不等于跳 lint" "$L"
: >"$LINT_LOG"
run env VELA_SKIP_TESTS=1 sh -c 'cd "$1" && git feat-done n1' x "$L"
check "应中止" [ "$rc" != 0 ]
check "没查到违规文件" linted Sources/n.swift
refute "查了没改的存量文件" linted Sources/Legacy.swift

begin "lint: 改了配置就查全部" "$L"
git -C "$N" rm -q Sources/n.swift
echo 'only_rules: [force_try]' >"$N/.swiftlint.yml"
git -C "$N" add -A && git -C "$N" commit -qm config || fail "提交失败"
: >"$LINT_LOG"
run lint_done n1
check "存量违规应中止" [ "$rc" != 0 ]
check "没查全部" linted Sources/Legacy.swift

begin "lint: VELA_SKIP_LINT=1 提交与收尾都跳过" "$L"
echo BADLINT >"$N/Sources/skip.swift"
git -C "$N" add -A
: >"$LINT_LOG"
run env VELA_SKIP_LINT=1 git -C "$N" commit -qm skip
check "提交应放行" [ "$rc" = 0 ]
run env VELA_SKIP_LINT=1 sh -c 'cd "$1" && VELA_SKIP_PUSH=1 git feat-done n1' x "$L"
check "收尾应通过 rc=$rc" [ "$rc" = 0 ]
refute "仍跑了 swiftlint" [ -s "$LINT_LOG" ]

begin "lint: 合并提交不查" "$L"
add_wt "$L" m1
add_wt "$L" m2
for w in m1 m2; do
  echo "let v = BADLINT_$w" >"$L/.worktree/$w/Sources/m.swift"
  git -C "$L/.worktree/$w" add -A && git -C "$L/.worktree/$w" commit -q --no-verify -m "$w" || fail "提交失败"
done
git -C "$L/.worktree/m1" merge feature/m2 >/dev/null 2>&1
echo 'let v = BADLINT' >"$L/.worktree/m1/Sources/m.swift"
git -C "$L/.worktree/m1" add -A
: >"$LINT_LOG"
commit_in "$L/.worktree/m1" merged
check "合并提交应放行 rc=$rc" [ "$rc" = 0 ]
refute "合并提交跑了 lint" [ -s "$LINT_LOG" ]

begin "lint: 没有 .swiftlint.yml 的老分支两处都跳过" "$L"
O="$L/.worktree/old"
mkdir -p "$O/Sources"
echo BADLINT >"$O/Sources/o.swift"
git -C "$O" add -A
: >"$LINT_LOG"
commit_in "$O" old
check "提交应放行" [ "$rc" = 0 ]
check "没提示先合 develop" has "先把 develop 合进分支"
run lint_done old
check "收尾应通过 rc=$rc" [ "$rc" = 0 ]
check "收尾没提示" has "先把 develop 合进分支"
refute "退回默认规则跑了 lint" [ -s "$LINT_LOG" ]

# ── 格式检查(假的 swiftformat:含 BADFMT 的文件算没排版;同真的一样报不带 /private 的路径)──
cat >"$T/lintbin/swiftformat" <<'FAKE'
#!/bin/sh
rc=0
for f; do
  case "$f" in *.swift) ;; *) continue ;; esac
  echo "fmt=$f" >>"$LINT_LOG"
  if grep -q BADFMT "$f"; then echo "${PWD#/private}/$f:1:1: error: (indent) bad"; rc=1; fi
done
exit $rc
FAKE
chmod +x "$T/lintbin/swiftformat"
echo '--indent 4' >"$L/.swiftformat"
git -C "$L" add -A && git -C "$L" commit -q --no-verify -m format-config || exit 2
add_wt "$L" f1
F="$L/.worktree/f1"

begin "format: 违规拦提交,给出可复制的修复命令" "$L"
mkdir -p "$F/Sources/a b"
echo BADFMT >"$F/Sources/a b/c d.swift"
git -C "$F" add -A
commit_in "$F" bad
check "应拦下" [ "$rc" != 0 ]
check "没给修复命令" has "修复: swiftformat 'Sources/a b/c d.swift'"
refute "输出里漏出临时目录" has "vela-lint."

begin "install: 没有 .git-blame-ignore-revs 时 git blame 照常" "$L"
check "没配 blame.ignoreRevsFile" git -C "$L" config blame.ignoreRevsFile
refute "临时仓库不该有这个文件" [ -e "$L/.git-blame-ignore-revs" ]
check "git blame 报错" git -C "$L" blame .swiftformat

begin "format: 没装时提交放行、收尾中止;VELA_SKIP_LINT 跳过" "$L"
run env PATH="$NO_LINT_PATH" git -C "$F" commit -qm nofmt
check "提交应放行" [ "$rc" = 0 ]
run env PATH="$NO_LINT_PATH" sh -c 'cd "$1" && git feat-done f1' x "$L"
check "收尾应中止" [ "$rc" != 0 ]
check "没给安装命令" has "brew install swiftformat"
run lint_done f1
check "收尾查出违规应中止" [ "$rc" != 0 ]
: >"$LINT_LOG"
run env VELA_SKIP_LINT=1 sh -c 'cd "$1" && VELA_SKIP_PUSH=1 git feat-done f1' x "$L"
check "逃生口应通过 rc=$rc" [ "$rc" = 0 ]
refute "仍跑了检查" [ -s "$LINT_LOG" ]

begin "format: 没有 .swiftformat 的分支跳过" "$L"
add_wt "$L" f2
git -C "$L/.worktree/f2" rm -q .swiftformat
echo BADFMT >"$L/.worktree/f2/Sources/o.swift"
git -C "$L/.worktree/f2" add -A
: >"$LINT_LOG"
commit_in "$L/.worktree/f2" old-fmt
check "提交应放行" [ "$rc" = 0 ]
check "没说跳过" has "跳过 swiftformat"
refute "仍跑了 swiftformat" grep -q '^fmt=' "$LINT_LOG"

export PATH=$OLD_PATH

# ── 真工具:假的 swiftformat 不读配置,测不出「配置把 worktree 整批排除」──
real_format=$(PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin command -v swiftformat || true)
if [ -n "$real_format" ]; then
  W="$T/realfmt"
  git init -q -b develop "$W" && cp "$SRC/../.swiftformat" "$W/" || exit 2
  printf '.worktree/\n' >"$W/.gitignore"
  git -C "$W" add -A && git -C "$W" commit -qm init || exit 2
  add_wt "$W" r1
  begin "format(真工具): 仓库的 .swiftformat 在 worktree 里真的查得出违规" "$W"
  mkdir -p "$W/.worktree/r1/Sources"
  printf 'let x  =  1\n' >"$W/.worktree/r1/Sources/B.swift"
  git -C "$W/.worktree/r1" add -A && git -C "$W/.worktree/r1" commit -qm bad || exit 2
  run env PATH="$(dirname "$real_format"):/usr/bin:/bin" sh -c '. "$1/limits.sh"; . "$1/lint.sh"
    printf "Sources/B.swift\0" >"$3"; vela_format "$2" "$3"' x "$SRC" "$W/.worktree/r1" "$T/fmtlist"
  check "没查出来" [ "$rc" != 0 ]
  check "没给修复命令" has "修复: swiftformat 'Sources/B.swift'"
else
  echo "skip format(真工具): 没装 swiftformat"
fi

real_lint=$(PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin command -v swiftlint || true)
if [ -n "$real_lint" ]; then
  L="$T/reallint"
  mkdir -p "$L/Sources" "$L/Tests" && cp "$SRC/../.swiftlint.yml" "$L/" && cp "$SRC/../Tests/.swiftlint.yml" "$L/Tests/" || exit 2
  git init -q -b develop "$L" || exit 2
  begin "lint(真工具): 超过 160 字符的代码行被拦,刚好 160 和长字符串放行" "$L"
  hasnt() { ! has "$1"; }
  pad() { printf "%0${1}d" 0 | tr 0 x; }
  # "let " + 名字 + " = 1":名字 152 → 整行 160
  printf 'let %s = 1\n' "$(pad 152)" >"$L/Sources/Ok.swift"
  printf 'let s = "%s"\n' "$(pad 200)" >"$L/Sources/Text.swift"
  printf 'let %s = 1\n' "$(pad 153)" >"$L/Sources/Long.swift"
  cp "$L/Sources/Long.swift" "$L/Tests/LongTest.swift"
  printf 'f("k", %s)\n' "$(pad 170)" >"$L/Sources/Quoted.swift"
  run env PATH="$(dirname "$real_lint"):/usr/bin:/bin" sh -c 'cd "$1" && swiftlint lint --strict --quiet' x "$L"
  check "超长行没被拦" has "Long.swift:1:1: error"
  check "测试目录里的超长行没被拦" has "LongTest.swift:1:1: error"
  check "短字符串后面的长代码没被拦" has "Quoted.swift:1:1: error"
  check "刚好 160 被误拦" hasnt "Ok.swift"
  check "长字符串被误拦" hasnt "Text.swift"
else
  echo "skip lint(真工具): 没装 swiftlint"
fi
