#!/bin/sh
# 时限、外壳、打断与 nohup 的用例。由 queue-test.sh source,共用它的临时目录、总时限与 check 函数,不单独跑。

begin "alarm+exec 包着的:排队时间不算;跑起来后时限照样生效"
hold_for 25
run perl -e 'alarm shift; exec @ARGV' 20 swift build quick
check "等待超过时限不该被杀,rc=$rc" [ "$rc" = 0 ]
check "没跑到" logged "E quick"
wait "$holder"
run perl -e 'alarm shift; exec @ARGV' 8 swift build long
check "跑起来后应 124,rc=$rc" [ "$rc" = 124 ]

begin "timeout / gtimeout 包着的:排队时间不算;跑起来后时限照样生效"
hold_for 25
bg "$T/wt-b" g.out gtimeout -k 5 20 swift build viag
g=$pid
run timeout 20 swift build quick
check "等待超过时限不该被杀,rc=$rc" [ "$rc" = 0 ]
wait "$g" || fail "gtimeout 那个被杀了"
wait "$holder"
run timeout 8 swift build long
check "跑起来后应 124,rc=$rc" [ "$rc" = 124 ]

begin "看穿外壳:timeout 选项、env、nice、rtk proxy"
hold_for 25
run timeout --kill-after=5 -s TERM --foreground 20 env -u NOPE A=1 nice -n 1 rtk proxy swift build wrapped
check "rc=$rc" [ "$rc" = 0 ]
check "没排队(顺序 $(starts))" [ "$(starts)" = "hold wrapped" ]
check "没等占位的跑完" [ "$(peak)" = 1 ]

begin "timeout 的各种写法都认得(含 BSD 版的 -f、-p 与合写)"
for opts in "-f" "-p" "-v" "-vk5" "-fk 5" "-pvs TERM" "-sTERM" "-k5" "--preserve-status"; do
  run perl -e 'require shift; print heavy_kind(@ARGV) // "no"' "$MAIN/.githooks/queue-heavy.pl" timeout $opts 8 swift build
  check "timeout $opts 认不出: $(cat "$T/out")" [ "$(cat "$T/out")" = swift ]
done

begin "--grace:外层被 TERM 后里面的收尾能做完;里层看不到一次性变量"
cat >"$T/slow-exit.sh" <<'SLOW'
trap 'sleep 8; echo finished >"$1"' EXIT
trap 'exit 143' TERM
: >"$1.up"
sleep 30 &
wait
SLOW
bg "$T/wt-a" slow.out perl "$Q" --limit 60 --grace 20 sh "$T/slow-exit.sh" "$T/flag"
slow=$pid
until_ok 600 [ -e "$T/flag.up" ] || fail "没起来"
kill -TERM "$slow"
wait "$slow"
rc=$?
check "应 143,rc=$rc" [ "$rc" = 143 ]
check "收尾被掐断了" grep -qx finished "$T/flag"
run perl "$Q" --limit 20 --grace 20 sh -c 'echo "${VELA_LIMIT_GRACE_ONCE:-unset} ${VELA_LIMIT_OWNER:-unset} $VELA_LIMIT_GRACE"'
check "一次性变量漏进去了: $(cat "$T/out")" [ "$(cat "$T/out")" = "unset unset 1" ]

begin "起它的进程没了:排队的不再开跑,位置留着;nohup 起的照跑"
hold
bg "$T/wt-a" outer.out sh -c 'swift build orphan >"$1" 2>&1 & wait' x "$T/orphan.out"
outer=$pid
bg "$T/wt-b" outer2.out sh -c 'nohup swift build kept >"$1" 2>&1 & wait' x "$T/kept.out"
outer2=$pid
until_ok 600 has_tickets 3 || fail "没排上"
kill -KILL "$outer" "$outer2"
until_ok 150 grep -q "起它的进程已经没了,不排了" "$T/orphan.out" || fail "没说不排了"
check "位置没留着" has_tickets 2
release
until_ok 600 logged "E kept" || fail "nohup 起的没跑"
refute "孤儿开跑了" logged "S orphan"

begin "nohup:排队和在跑时收到 HUP 都不停,命令也保持忽略"
bg "$T/wt-a" n1.out nohup swift build hold-n1
n1=$pid
until_ok 600 [ -s "$RUN_LOG.hold-n1.pid" ] || fail "没起来"
bg "$T/wt-b" n2.out nohup swift build nohup2
n2=$pid
until_ok 600 has_tickets 2 || fail "第二个没排上"
kill -HUP "$n1" "$n2" "$(cat "$RUN_LOG.hold-n1.pid")"
sleep 1
: >"$RUN_LOG.release"
wait "$n1" || fail "在跑的那个没跑完"
wait "$n2" || fail "排队的那个没跑完"
check "没跑完" logged "E hold-n1"
check "没跑完" logged "E nohup2"

# ── ps 卡住(2026-12-26 整台机器起新程序被系统挡住,ps 十几分钟不返回)──
mkdir -p "$T/slowps"
printf '#!/bin/sh\nsleep 60\n' >"$T/slowps/ps"
chmod +x "$T/slowps/ps"
# since <开始秒>:过了几秒
since() { echo $(($(date +%s) - $1)); }

begin "ps 卡住:到点与被打断照样收掉,不等 ps"
at=$(date +%s)
run env PATH="$T/slowps:$PATH" VELA_QUEUE_RUN_LIMIT=2 swift build tree
check "应 124,rc=$rc" [ "$rc" = 124 ]
check "到点后等了 $(since "$at") 秒" [ "$(since "$at")" -lt 45 ]
refute "同组的子进程还活着" alive "$(cat "$RUN_LOG.grandchild")"
rm -f "$RUN_LOG.grandchild"
bg "$T/wt-a" tree.out env PATH="$T/slowps:$PATH" swift build tree
tree=$pid
until_ok 600 [ -s "$RUN_LOG.grandchild" ] || fail "没起来"
at=$(date +%s)
kill -TERM "$tree"
wait "$tree"
rc=$?
check "应 143,rc=$rc" [ "$rc" = 143 ]
check "打断后等了 $(since "$at") 秒" [ "$(since "$at")" -lt 45 ]
refute "同组的子进程还活着" alive "$(cat "$RUN_LOG.grandchild")"

begin "ps 卡住:排队脚本被 kill -9,任务照样很快收掉"
bg "$T/wt-a" tree.out env PATH="$T/slowps:$PATH" swift build tree
holder=$pid
until_ok 600 [ -s "$RUN_LOG.grandchild" ] || fail "没起来"
at=$(date +%s)
kill -KILL "$holder"
until_ok 600 sh -c '! kill -0 "$(cat "$1")"' x "$RUN_LOG.grandchild" || fail "原任务还活着"
check "收掉用了 $(since "$at") 秒" [ "$(since "$at")" -lt 45 ]

begin "ps 卡住:查上级最多等几秒,查不到就照常排队"
hold
at=$(date +%s)
run env PATH="$T/slowps:$PATH" VELA_QUEUE_LIMIT=2 swift build never
check "应 75,rc=$rc" [ "$rc" = 75 ]
check "等了 $(since "$at") 秒" [ "$(since "$at")" -lt 45 ]
release

begin "清了环境的里层调用不发票,同一工作树保住的位置还在"
rm -f "$RUN_LOG.release"
bg "$T/wt-a" hc.out swift build holdclean
holder=$pid
until_ok 600 logged "S holdclean" || fail "占位任务没起来"
bg "$T/wt-a" w.out swift build reserved
waiting=$pid
until_ok 600 grep -q "排队中" "$T/w.out" || fail "没排上"
kill -TERM "$waiting"
wait "$waiting"
release
check "里层没跑" logged "E inner"
check "保住的位置丢了(剩 $(tickets) 张票)" [ "$(tickets)" = 1 ]

# ── 不排队的调用怎么换成真命令(原因见 queue-front.sh 文件头)──
begin "轻活与重入由 sh 直接换成真命令,不进 perl"
mkdir -p "$T/perlbin"
printf '#!/bin/sh\necho "$*" >>"%s/perl.seen"\nexec /usr/bin/perl "$@"\n' "$T" >"$T/perlbin/perl"
chmod +x "$T/perlbin/perl"
rm -f "$T/perl.seen"
for args in "swift package resolve" "swift --version" "timeout 5 ls /" "gtimeout 5 ls /"; do
  run env PATH="$T/perlbin:$PATH" $args
  check "$args 失败 rc=$rc" [ "$rc" = 0 ]
done
refute "轻活进了 perl" [ -e "$T/perl.seen" ]
run env PATH="$T/perlbin:$PATH" swift build nest
check "rc=$rc" [ "$rc" = 0 ]
check "里层没跑" logged "E inner"
check "外层应进 perl" grep -q "build nest" "$T/perl.seen"
refute "里层进了 perl" grep -q "inner" "$T/perl.seen"

begin "同名的环境变量原样传给真命令"
run env name=a dir=b real=c IFS=x swift run env-check
check "rc=$rc" [ "$rc" = 0 ]
check "变量被改了: $(cat "$T/out")" grep -qx "vars: a b c" "$T/out"

begin "queue.pl 里不排队的命令:退出码、打断、外面的时限都照传"
run perl "$Q" sh -c 'exit 7'
check "rc=$rc" [ "$rc" = 7 ]
run perl -e 'alarm shift; exec @ARGV' 1 perl "$Q" sleep 71
check "应 142,rc=$rc" [ "$rc" = 142 ]
refute "到点后命令还在" pgrep -f "^sleep 71$"
bg "$T/wt-a" direct.out perl "$Q" sleep 72
direct=$pid
until_ok 100 pgrep -f "^sleep 72$" || fail "没起来"
kill -TERM "$direct"
wait "$direct"
rc=$?
check "应 143,rc=$rc" [ "$rc" = 143 ]
refute "打断后命令还在" pgrep -f "^sleep 72$"

begin "终端里按 Ctrl-C:不排队的命令收到,且只收到一次"
cat >"$T/int.sh" <<'INT'
trap 'echo int >>"$1.int"' INT
: >"$1.ready"
n=0
while [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
INT
for how in "" "timeout 20" "gtimeout 20"; do
  f="$T/int.${how%% *}"
  { until_ok 300 [ -e "$f.ready" ]; printf '\003'; sleep 4; } | run script -q /dev/null perl "$Q" $how sh "$T/int.sh" "$f"
  check "$how 应收到 1 次,实为 $(grep -c int "$f.int" 2>/dev/null)" [ "$(grep -c int "$f.int" 2>/dev/null)" = 1 ]
done

begin "queue*.pl 里 exec 只出现在 fork 出来的子进程里"
bad=$(awk '/^ *#/ {next} /if \(!\$(pid|child)\) \{/ {forked = 1} /^  \}/ {forked = 0} /(^|[^A-Za-z_])exec[ (]/ && !forked {print FILENAME ":" FNR}' "$MAIN"/.githooks/queue*.pl)
check "原地 exec: $bad" [ -z "$bad" ]
