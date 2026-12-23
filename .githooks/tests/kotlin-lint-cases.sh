#!/bin/sh
# Kotlin 门禁(lint.sh 的 vela_kotlin_*)的用例。由 worktree-scripts-test.sh source,共用它的
# 临时目录、总时限与 check 函数,不单独跑。用假的 gradlew:含 BADKT 的文件算没排版,含 BADLINT 的算 lint 错误。

export KT_LOG="$T/kt.log" VELA_KOTLIN_LINT_LIMIT=10 VELA_ANDROID_LINT_LIMIT=10
K="$T/kotlin"
make_repo "$K" "$T/kotlin-origin.git"
mkdir -p "$K/android/app/src" "$K/android/gradle" "$T/jdk/bin" "$T/sdk"
printf '#!/bin/sh\n' >"$T/jdk/bin/java" && chmod +x "$T/jdk/bin/java"
cat >"$K/android/gradlew" <<'FAKE'
#!/bin/sh
echo "task=$1" >>"$KT_LOG"
find . -name '*.kt' | sed 's/^/file=/' >>"$KT_LOG"
case "$1" in spotlessCheck) bad=BADKT ;; *) bad=BADLINT ;; esac
hit=$(grep -rl "$bad" --include='*.kt' .) || exit 0
printf '> Task noise\n* What went wrong:\n%s\n* Try:\n> hint\n' "$hit"
exit 1
FAKE
echo 'val a = 1' >"$K/android/app/src/Old.kt"
echo '// build' >"$K/android/build.gradle.kts"
git -C "$K" add -A && git -C "$K" commit -q --no-verify -m android || exit 2
add_wt "$K" k1
KN="$K/.worktree/k1"
kt_commit() { run env JAVA_HOME="$T/jdk" ANDROID_HOME="$T/sdk" git -C "$KN" commit -qm "$1"; }
kt_done() { run env JAVA_HOME="$T/jdk" ANDROID_HOME="$T/sdk" VELA_SKIP_TESTS=1 VELA_SKIP_PUSH=1 "$@" sh -c 'cd "$1" && git feat-done k1' x "$K"; }

begin "kotlin: 提交查暂存内容,只查改动的文件,给修复命令" "$K"
: >"$KT_LOG"
echo BADKT >"$KN/android/app/src/New.kt"
git -C "$KN" add -A
echo 'val b = 1' >"$KN/android/app/src/New.kt" # 工作区改好了但没 git add
kt_commit bad
check "应拦下" [ "$rc" != 0 ]
check "没报是哪个文件" has "app/src/New.kt"
check "没给修复命令" has "./gradlew spotlessApply"
refute "gradle 的杂音没滤掉" has "Task noise"
refute "查了没改的文件" grep -q Old.kt "$KT_LOG"
refute "提交时跑了 Android Lint" grep -q lintDebug "$KT_LOG"
git -C "$KN" add -A
kt_commit good
check "改好后应放行 rc=$rc" [ "$rc" = 0 ]

begin "kotlin: 提交里带构建脚本(.kts)也照常查" "$K"
: >"$KT_LOG"
echo '// changed' >"$KN/android/build.gradle.kts"
git -C "$KN" add -A
kt_commit kts
check "应放行 rc=$rc" [ "$rc" = 0 ]
check "没查" grep -q spotlessCheck "$KT_LOG"

begin "kotlin: 没动 Kotlin 的提交不启动 gradle" "$K"
: >"$KT_LOG"
echo doc >"$KN/android/README.md"
git -C "$KN" add -A
kt_commit doc
check "应放行" [ "$rc" = 0 ]
refute "启动了 gradle" [ -s "$KT_LOG" ]

begin "kotlin: 缺 JDK 时提交放行、收尾中止" "$K"
echo 'val c = BADLINT' >"$KN/android/app/src/C.kt"
git -C "$KN" add -A
run env JAVA_HOME="$T/nojdk" ANDROID_HOME="$T/sdk" git -C "$KN" commit -qm nojdk
check "提交应放行" [ "$rc" = 0 ]
check "没提示" has "缺 JDK 17"
kt_done JAVA_HOME="$T/nojdk"
check "收尾应中止" [ "$rc" != 0 ]
check "没说缺什么" has "缺 JDK 17"

begin "kotlin: 收尾全量查排版并跑 Android Lint,错误中止" "$K"
: >"$KT_LOG"
kt_done
check "应中止" [ "$rc" != 0 ]
check "没查全部文件" grep -q Old.kt "$KT_LOG"
check "没报 lint 错误" has "app/src/C.kt"
check "worktree 没了" [ -d "$KN" ]

begin "kotlin: VELA_SKIP_LINT=1 一起跳过" "$K"
: >"$KT_LOG"
kt_done VELA_SKIP_LINT=1
check "收尾应通过 rc=$rc" [ "$rc" = 0 ]
refute "仍启动了 gradle" [ -s "$KT_LOG" ]
