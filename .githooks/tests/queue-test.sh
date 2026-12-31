#!/bin/sh
# 全机重活排队(.githooks/queue.pl、queue-front.sh、android/gradlew 里那一段)的自动化测试。
#
# 怎么跑:  sh .githooks/tests/queue-test.sh
# 要多久:  三到五分钟;总时限 VELA_TEST_LIMIT 秒(默认 600),到点杀掉、清理并返回 124。
# 依赖:    git、perl、bash、zsh、/usr/bin/timeout(macOS 自带)。
# 隔离:    全部在 mktemp 的临时仓库里做(假 swift、假 rtk),HOME 与 git 全局配置也指到临时目录。
# 反证:    VELA_TEST_SRC=<改坏的 .githooks 副本> 指定被测脚本来源,应当出现 FAIL。
# 机器很忙时起一串进程要好几秒,所以能靠「放行」对时的不靠秒数;靠秒数的留足余量。
# 生命期:  长期在仓库里;自己起的进程最长 120 秒自灭,退出时清掉。

if [ -z "${VELA_TEST_INNER:-}" ]; then
  self=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
  here=$(cd "$(dirname "$0")/../.." && pwd -P)/.build/tmp # 临时文件一律在所在检出里,拆 worktree 时一起删
  mkdir -p "$here" && tmp=$(mktemp -d "$here/vela-queue-test.XXXXXX") || exit 1
  export GIT_CEILING_DIRECTORIES="$here" # 临时仓库没建成时,git 不许往上找到真仓库
  tmp=$(cd "$tmp" && pwd -P)
  VELA_TEST_INNER="$tmp" perl -e '
    my ($limit, @cmd) = @ARGV;
    my $pid = fork() // die;
    if (!$pid) { setpgrp(0, 0); exec @cmd; die; }
    my $stop = sub { kill "TERM", -$pid; sleep 2; kill "KILL", -$pid };
    $SIG{INT} = $SIG{TERM} = $SIG{HUP} = sub { $stop->(); waitpid($pid, 0); exit 130 };
    $SIG{ALRM} = sub { print STDERR "⏱  整套测试等到上限($limit 秒),停在最后一个打印的用例之后\n"; $stop->(); waitpid($pid, 0); exit 124 };
    alarm $limit;
    waitpid($pid, 0);
    exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
  ' -- "${VELA_TEST_LIMIT:-600}" sh "$self"
  rc=$?
  pkill -KILL -f "$tmp" 2>/dev/null
  chmod -R u+w "$tmp" 2>/dev/null
  rm -rf "$tmp"
  exit "$rc"
fi

T="$VELA_TEST_INNER"
SRC="${VELA_TEST_SRC:-$(cd "$(dirname "$0")/.." && pwd -P)}"
for file in "$SRC"/queue*.pl; do perl -c "$file" 2>"$T/syntax" || { cat "$T/syntax"; exit 2; }; done
for file in "$SRC/queue-front.sh" "$SRC/limits.sh"; do sh -n "$file" || exit 2; done
GRADLEW="${VELA_TEST_GRADLEW:-$(cd "$(dirname "$0")/../.." && pwd -P)/android/gradlew}"

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
unset VELA_QUEUE_TICKET VELA_SKIP_QUEUE VELA_QUEUE_PASS VELA_QUEUE_LIMIT VELA_QUEUE_RUN_LIMIT CLAUDE_ENV_FILE
mkdir -p "$T/home" "$T/bin"
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/home/gitconfig"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export VELA_LIMIT_GRACE=1

# 假 swift:build/test 时记下开始与结束;第三个参数决定干什么。
cat >"$T/bin/swift" <<'FAKE'
#!/bin/sh
case "$*" in "run env-check") echo "vars: $name $dir $real"; exit 0 ;; esac
case "$1" in build|test) ;; *) echo "light: $*"; exit 0 ;; esac
case "$*" in *--show-bin-path*|*--help*) echo "light: $*"; exit 0 ;; esac
tag=${2:-none}
[ -z "${RUN_LOG:-}" ] || echo "S $tag" >>"$RUN_LOG"
rc=0
case "$tag" in
  pass*) shift 2; for a in "$@"; do printf '[%s]\n' "$a"; done; echo to-stderr >&2; rc=7 ;;
  nest*) swift build inner; rc=$? ;;
  clean*) env -i PATH="$PATH" HOME="$HOME" RUN_LOG="$RUN_LOG" swift build inner; rc=$? ;;
  # 放行后清掉环境再调一次
  holdclean*) n=0
    while [ ! -e "$RUN_LOG.release" ] && [ "$n" -lt 1200 ]; do sleep 0.1; n=$((n + 1)); done
    env -i PATH="$PATH" HOME="$HOME" RUN_LOG="$RUN_LOG" swift build inner; rc=$? ;;
  # hold 开头的占着位置,直到测试放行(最多 120 秒)
  hold*) echo $$ >"$RUN_LOG.$tag.pid"; n=0
    while [ ! -e "$RUN_LOG.release" ] && [ "$n" -lt 1200 ]; do sleep 0.1; n=$((n + 1)); done ;;
  tree*) sleep 90 & echo $! >"$RUN_LOG.grandchild"; wait ;;
  long*) sleep 90 ;;
  *) [ -z "${RUN_LOG:-}" ] || echo $$ >"$RUN_LOG.$tag.pid"
    sleep "${FAKE_SLEEP:-0}" ;;
esac
[ -z "${RUN_LOG:-}" ] || echo "E $tag" >>"$RUN_LOG"
exit "$rc"
FAKE
printf '#!/bin/sh\n[ "$1" != proxy ] || shift\nexec "$@"\n' >"$T/bin/rtk"
chmod +x "$T/bin/swift" "$T/bin/rtk"
ln -s /usr/bin/timeout "$T/bin/gtimeout"

MAIN="$T/main"
git init -q -b develop "$MAIN" || exit 2
mkdir -p "$MAIN/.githooks" "$MAIN/android"
cp -R "$SRC/." "$MAIN/.githooks/"
git -C "$MAIN" add -A && git -C "$MAIN" commit -qm init || exit 2
Q="$MAIN/.githooks/queue.pl"
QDIR="$MAIN/.git/vela-queue"
SHIM="$MAIN/.githooks/queue-bin"
export PATH="$SHIM:$T/bin:/usr/bin:/bin:/usr/sbin:/sbin"
git -C "$MAIN" config vela.queueMax 1 # 下面的用例按一次一个写;看 CPU 并行的单独测
for w in a b c d; do git -C "$MAIN" worktree add -q -b "feature/$w" "$T/wt-$w" develop || exit 2; done
mkdir -p "$T/wt-a/sub"

fails=0
cases=0
case_name=""
case_ok=1
fail() { echo "   - $*"; case_ok=0; }
check() { check_msg=$1; shift; "$@" >/dev/null 2>&1 || fail "$check_msg"; }
refute() { check_msg=$1; shift; if "$@" >/dev/null 2>&1; then fail "$check_msg"; fi; }
finish() {
  [ -n "$case_name" ] || return 0
  if [ "$case_ok" = 1 ]; then echo "ok   $case_name"; else
    echo "FAIL $case_name"; cat "$T/out" "$T/err" 2>/dev/null | tail -n 12 | sed 's/^/   | /'; fails=$((fails + 1)); fi
  # 上一个用例留下的进程与票不带到下一个
  pkill -KILL -f "$T/(bin|main/.githooks)/" 2>/dev/null
  rm -rf "$QDIR"
}
begin() {
  finish
  case_name=$1
  case_ok=1
  cases=$((cases + 1))
  : >"$T/out"
  : >"$T/err"
  RUN_LOG="$T/run.$cases"
  export RUN_LOG
  : >"$RUN_LOG"
}
# run 命令…:带 90 秒上限跑一次,stdout、stderr 分开记
run() { perl -e 'alarm shift; exec @ARGV' 90 "$@" >"$T/out" 2>"$T/err"; rc=$?; }
# 有上限的等待:最多 n 个 0.1 秒
until_ok() {
  un_n=$1
  shift
  while ! "$@" >/dev/null 2>&1; do
    un_n=$((un_n - 1))
    [ "$un_n" -gt 0 ] || return 1
    sleep 0.1
  done
}
alive() { kill -0 "$1" 2>/dev/null; }
logged() { grep -qx "$1" "$RUN_LOG"; }
starts() { sed -n 's/^S //p' "$RUN_LOG" | tr '\n' ' ' | sed 's/ $//'; }
peak() { awk '/^S /{n++; if (n > m) m = n} /^E /{n--} END {print m + 0}' "$RUN_LOG"; }
tickets() { ls "$QDIR" 2>/dev/null | grep -c '^[0-9]*$'; }
has_tickets() { [ "$(tickets)" -ge "$1" ]; }
# bg <目录> <输出文件名> 命令…:后台起,进程号放在 pid
bg() {
  bg_dir=$1
  bg_out=$2
  shift 2
  (cd "$bg_dir" && exec "$@") >"$T/$bg_out" 2>&1 &
  pid=$!
}
# hold:先让一个任务占住位置,release 放行并等它走完;hold_for <秒>:到点自己放行
hold() {
  rm -f "$RUN_LOG.release"
  bg "$T/wt-d" hold.out swift build hold
  holder=$pid
  until_ok 600 logged "S hold" || fail "占位任务没起来"
}
release() { : >"$RUN_LOG.release"; wait "$holder"; }
hold_for() {
  hold
  (sleep "$1"; : >"$RUN_LOG.release") >/dev/null 2>&1 &
}

begin "同时 6 个:任意时刻最多 1 个在跑,按到达顺序"
pids=""
for i in 1 2 3 4 5 6; do
  bg "$T/wt-a" "six.$i" env FAKE_SLEEP=0.3 swift build "j$i"
  pids="$pids $pid"
  until_ok 600 sh -c 'n=$(ls "$1" 2>/dev/null | grep -c "^[0-9]*$"); [ "$n" -ge "$2" ] || grep -qx "E j$2" "$3"' x "$QDIR" "$i" "$RUN_LOG" || fail "第 $i 个没排上"
done
for p in $pids; do wait "$p" || fail "有任务失败"; done
check "最多应 1 个,实为 $(peak)" [ "$(peak)" = 1 ]
check "顺序不对: $(starts)" [ "$(starts)" = "j1 j2 j3 j4 j5 j6" ]
check "票没删干净" [ "$(tickets)" = 0 ]
check "流水应 6 行" [ "$(($(wc -l <"$QDIR/log")))" = 6 ]

begin "queueSlots=2 时最多 2 个;非法值当 1"
git -C "$MAIN" config vela.queueSlots 2
pids=""
for i in 1 2 3 4; do bg "$T/wt-a" "two.$i" env FAKE_SLEEP=5 swift build "j$i"; pids="$pids $pid"; done
for p in $pids; do wait "$p" || fail "有任务失败"; done
check "最多应 2 个,实为 $(peak)" [ "$(peak)" = 2 ]
git -C "$MAIN" config vela.queueSlots abc
: >"$RUN_LOG"
pids=""
for i in 1 2; do bg "$T/wt-a" "bad.$i" env FAKE_SLEEP=1 swift build "j$i"; pids="$pids $pid"; done
for p in $pids; do wait "$p" || fail "有任务失败"; done
check "非法值应当 1,实为 $(peak)" [ "$(peak)" = 1 ]
git -C "$MAIN" config --unset vela.queueSlots

# 假 iostat:第一行是开机以来的平均(应当不看),第二行按 $T/idle 里的空闲百分比报
printf '#!/bin/sh\necho "      cpu    load average"\necho " us sy id   1m   5m   15m"\necho "  1  1 98  1.0 1.0 1.0"\n[ ! -s "%s" ] || echo " 1 1 $(cat "%s")  1.0 1.0 1.0"\n' "$T/idle" "$T/idle" >"$T/bin/iostat"
chmod +x "$T/bin/iostat"
parallel_on() { git -C "$MAIN" config --unset vela.queueMax; git -C "$MAIN" config vela.queueWarmup "$1"; echo "$2" >"$T/idle"; }
parallel_off() { git -C "$MAIN" config vela.queueMax 1; git -C "$MAIN" config --unset vela.queueWarmup; }

begin "CPU 闲:别的工作树一起跑,最多 3 个"
parallel_on 1 80
hold
for w in a b c; do bg "$T/wt-$w" "par.$w" swift build "hold$w"; eval "p_$w=\$pid"; until_ok 600 has_tickets 2; done
until_ok 300 sh -c '[ "$(grep -c "^S " "$1")" = 3 ]' x "$RUN_LOG" || fail "没有 3 个一起跑: $(starts)"
sleep 4
check "超过了 3 个: $(starts)" [ "$(peak)" = 3 ]
release
for p in $p_a $p_b $p_c; do wait "$p" || fail "有任务失败"; done
check "没说并行" grep -q "一起跑" "$T/par.a" "$T/par.b" "$T/par.c"
parallel_off

begin "CPU 忙、量不出来、刚开跑、同一个工作树:都不并行"
parallel_on 1 20
hold
bg "$T/wt-a" busy.out swift build busy
p_busy=$pid
sleep 5
refute "CPU 忙还并行" logged "S busy"
: >"$T/idle"
sleep 5
refute "量不出来还并行" logged "S busy"
echo 80 >"$T/idle"
git -C "$MAIN" config vela.queueWarmup 60
release
wait "$p_busy" || fail "busy 失败"
: >"$RUN_LOG" # hold 靠日志认占位任务起来了没有,上一轮的要清掉
hold
bg "$T/wt-a" warm.out swift build warm
p_warm=$pid
sleep 5
refute "前一个刚开跑就并行" logged "S warm"
release
wait "$p_warm" || fail "warm 失败"
git -C "$MAIN" config vela.queueWarmup 1
: >"$RUN_LOG"
hold
bg "$T/wt-d" same.out swift build same
p_same=$pid
sleep 6
refute "同一个工作树并行了" logged "S same"
release
wait "$p_same" || fail "same 失败"
parallel_off

begin "占位的进程被 kill -9 后:原任务整棵收掉,下一个能接上"
bg "$T/wt-a" tree.out swift build tree
holder=$pid
until_ok 600 [ -s "$RUN_LOG.grandchild" ] || fail "占位任务没起来"
bg "$T/wt-a" next.out swift build next
next=$pid
until_ok 600 has_tickets 2 || fail "下一个没排上"
refute "占位时下一个就跑了" logged "S next"
kill -KILL "$holder"
until_ok 150 logged "E next" || fail "5 秒内没接上"
wait "$next" || fail "下一个失败"
until_ok 150 sh -c '! kill -0 "$(cat "$1")"' x "$RUN_LOG.grandchild" || fail "原任务 5 秒后还活着"

begin "排队中被 TERM:同一工作树重来回到原位,别的工作树占不了"
hold
bg "$T/wt-a" a1.out swift build a1
a1=$pid
until_ok 600 has_tickets 2 || fail "a1 没排上"
bg "$T/wt-b" b.out swift build b
b=$pid
until_ok 600 has_tickets 3 || fail "b 没排上"
kill -TERM "$a1"
wait "$a1"
check "a1 应按 143 退出" [ $? = 143 ]
bg "$T/wt-c" c.out swift build c
c=$pid
until_ok 600 has_tickets 4 || fail "c 没排上"
bg "$T/wt-a/sub" a2.out swift build a2
a2=$pid
# a2 接回 a1 的票(票数不变),它排上了再放行
until_ok 600 grep -q "排队中" "$T/a2.out" || fail "a2 没排上"
release
wait "$a2" || fail "a2 失败"
wait "$b" || fail "b 失败"
wait "$c" || fail "c 失败"
check "顺序不对: $(starts)" [ "$(starts)" = "hold a2 b c" ]

begin "重入不死锁"
run swift build nest
check "rc=$rc" [ "$rc" = 0 ]
check "内层没跑" logged "E inner"
run perl "$Q" --limit 20 sh -c 'swift build inner2'
check "rc=$rc" [ "$rc" = 0 ]
check "内层没跑" logged "E inner2"

begin "占着位置时里面清了环境再调,不会等自己"
run env VELA_QUEUE_LIMIT=10 swift build clean
check "rc=$rc" [ "$rc" = 0 ]
check "内层没跑" logged "E inner"
refute "内层去排队了" grep -q "排队中" "$T/err"
check "票没删干净" [ "$(tickets)" = 0 ]

begin "轻活不排队"
hold
for args in "package resolve" "run x" "--version" "build --show-bin-path" "test --help"; do
  run swift $args
  check "swift $args 失败 rc=$rc" [ "$rc" = 0 ]
  check "swift $args 没直接跑" grep -qx "light: $args" "$T/out"
  refute "swift $args 打了排队的字" [ -s "$T/err" ]
done
run timeout 5 ls "$T"
check "timeout ls 失败" [ "$rc" = 0 ]
check "占位的还应在跑" alive "$holder"
release

begin "VELA_QUEUE_TICKET 指向不存在的文件时照样排"
hold
bg "$T/wt-a" after.out env VELA_QUEUE_TICKET="$T/nope" swift build after
after=$pid
until_ok 600 grep -q "排队中" "$T/after.out" || fail "没说在排队"
release
wait "$after" || fail "没跑成"
check "没排队" [ "$(peak)" = 1 ]
check "没说轮到了" grep -q "轮到了" "$T/after.out"

begin "等到上限退出 75"
hold
run env VELA_QUEUE_LIMIT=2 swift build never
check "rc=$rc" [ "$rc" = 75 ]
check "没说停在哪" grep -q "等到上限了(2 秒),停在:排队" "$T/err"
refute "不该跑" logged "S never"
release

begin "退出码、stdout、stderr、带空格引号的参数原样透传(不等与等过都一样)"
printf '[a b]\n["q" $x]\n[]\n' >"$T/want"
run swift build pass "a b" '"q" $x' ""
check "rc=$rc" [ "$rc" = 7 ]
check "stdout 变了" cmp -s "$T/want" "$T/out"
check "不等时 stderr 多了字" [ "$(cat "$T/err")" = to-stderr ]
hold
(until_ok 600 grep -q "排队中" "$T/err"; : >"$RUN_LOG.release") >/dev/null 2>&1 &
run swift build pass "a b" '"q" $x' ""
check "等过后 rc=$rc" [ "$rc" = 7 ]
check "等过后 stdout 变了" cmp -s "$T/want" "$T/out"
check "stderr 丢了命令的输出" grep -qx to-stderr "$T/err"

begin "运行中收到 TERM:子孙进程都没了,位置放出来"
bg "$T/wt-a" tree.out swift build tree
tree=$pid
until_ok 600 [ -s "$RUN_LOG.grandchild" ] || fail "没起来"
kill -TERM "$tree"
wait "$tree"
rc=$?
check "应 143,rc=$rc" [ "$rc" = 143 ]
sleep 0.3
refute "孙进程还活着" alive "$(cat "$RUN_LOG.grandchild")"
check "票没删" [ "$(tickets)" = 0 ]
run swift build after
check "位置没放出来" [ "$rc" = 0 ]

begin "运行时限:VELA_QUEUE_RUN_LIMIT"
run env VELA_QUEUE_RUN_LIMIT=1 swift build long
check "应 124,rc=$rc" [ "$rc" = 124 ]

begin "队列目录建不了时照样执行;VELA_SKIP_QUEUE=1 也直接执行"
: >"$QDIR"
run swift build pass x
check "rc=$rc" [ "$rc" = 7 ]
check "命令没跑" grep -qx '\[x\]' "$T/out"
check "没出声" grep -q "直接执行" "$T/err"
rm -f "$QDIR"
hold
run env VELA_SKIP_QUEUE=1 swift build skip
check "rc=$rc" [ "$rc" = 0 ]
check "占位的还应在跑" alive "$holder"
release

begin "现状:列出在跑、排队、最近跑完的;流水超过 1000 行只留 500 行"
mkdir -p "$QDIR"
awk 'BEGIN { for (i = 1; i <= 1000; i++) print "t\tw\tc" i "\t0\t0\t0\t0" }' >"$QDIR/log"
run swift build first
check "流水应剩 500 行,实为 $(wc -l <"$QDIR/log")" [ "$(($(wc -l <"$QDIR/log")))" = 500 ]
hold
bg "$T/wt-b" w.out swift build waiting-one
waiting=$pid
until_ok 600 has_tickets 2 || fail "没排上"
run perl "$Q"
check "rc=$rc" [ "$rc" = 0 ]
check "没列在跑的" grep -q "wt-d.*swift build hold" "$T/out"
check "没列排队的" grep -q "wt-b.*swift build waiting-one" "$T/out"
check "没列跑完的" grep -q "swift build first" "$T/out"
release
wait "$waiting"

begin "--claude-env:写出的那行 source 两遍 PATH 只加一次,sh、bash、zsh 都行"
run perl "$Q" --claude-env
check "没设变量应安静退出 0" [ "$rc" = 0 ]
refute "往外打了东西" [ -s "$T/out" ]
: >"$T/envfile"
for i in 1 2; do
  run env CLAUDE_ENV_FILE="$T/envfile" perl "$Q" --claude-env
  check "rc=$rc" [ "$rc" = 0 ]
  refute "stdout 有东西" [ -s "$T/out" ]
done
check "应只写一行" [ "$(($(wc -l <"$T/envfile")))" = 1 ]
for shell in /bin/sh /bin/bash /bin/zsh; do
  got=$("$shell" -c 'PATH=/usr/bin:/bin; . "$1"; . "$1"; printf %s "$PATH"' x "$T/envfile")
  check "$shell: PATH 是 $got" [ "$got" = "$SHIM:/usr/bin:/bin" ]
done

begin "swift 链接不会调到自己(PATH 里有多份 queue-bin)"
run env PATH="$SHIM:$T/wt-a/.githooks/queue-bin:$SHIM//:$PATH" swift --version
check "rc=$rc" [ "$rc" = 0 ]
check "没走到真的那个" grep -qx "light: --version" "$T/out"

begin "gradlew:有没有 GIT_DIR 都对,spotlessCheck 不排队,仓库外照常跑"
{
  echo '#!/bin/sh'
  sed -n '/^# ── vela 排队 ──/,/^# ── vela 排队结束 ──/p' "$GRADLEW"
  echo 'echo "gradle $* pass=${VELA_QUEUE_PASS:-unset}"'
  echo '[ -z "${RUN_LOG:-}" ] || echo "S gradle-$1" >>"$RUN_LOG"'
} >"$T/wt-a/android.gradlew"
check "gradlew 里没有排队那一段" grep -q queue.pl "$T/wt-a/android.gradlew"
mkdir -p "$T/wt-a/android" "$T/export/android"
mv "$T/wt-a/android.gradlew" "$T/wt-a/android/gradlew"
chmod +x "$T/wt-a/android/gradlew"
cp "$T/wt-a/android/gradlew" "$T/export/android/gradlew"
gitdir=$(git -C "$T/wt-a" rev-parse --absolute-git-dir)
for env_git in "" "GIT_DIR=$gitdir"; do
  : >"$RUN_LOG"
  hold
  run env $env_git sh -c 'cd "$1" && sh gradlew spotlessCheck --console=plain' x "$T/wt-a/android"
  check "spotlessCheck rc=$rc($env_git)" [ "$rc" = 0 ]
  check "spotlessCheck 排队了($env_git)" alive "$holder"
  check "没跑到($env_git)" grep -qx "gradle spotlessCheck --console=plain pass=unset" "$T/out"
  run env $env_git sh -c 'cd "$1" && sh "$2/export/android/gradlew" assembleDebug' x "$T" "$T"
  check "仓库外的副本应直接跑($env_git)" alive "$holder"
  check "仓库外 rc=$rc" grep -qx "gradle assembleDebug pass=unset" "$T/out"
  bg "$T/wt-a/android" gradle.out env $env_git ./gradlew :app:testDebugUnitTest
  heavy=$pid
  until_ok 600 grep -q "排队中" "$T/gradle.out" || fail "测试任务没排队($env_git)"
  release
  wait "$heavy" || fail "测试任务没跑成($env_git)"
  check "PASS 漏进去了($env_git)" grep -qx "gradle :app:testDebugUnitTest pass=unset" "$T/gradle.out"
done

. "$(dirname "$0")/queue-limit-cases.sh"

finish
echo "── $cases 个用例,失败 $fails"
[ "$fails" = 0 ]
