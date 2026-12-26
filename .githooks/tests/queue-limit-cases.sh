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
