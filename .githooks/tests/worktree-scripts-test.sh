#!/bin/sh
# 开工/收尾脚本(limits / worktree-setup / worktree-teardown / feat / feat-done)与 lint 门禁
# (lint.sh / pre-commit,用例在 lint-cases.sh、kotlin-lint-cases.sh)的自动化测试。
#
# 怎么跑:  sh .githooks/tests/worktree-scripts-test.sh
# 要多久:  约 1 分钟;总时限 VELA_TEST_LIMIT 秒(默认 240),到点杀掉、清理并返回 124。
# 依赖:    git、perl、cc、lsof(macOS,APFS)。
# 隔离:    全部在 mktemp 的临时仓库里做(裸仓库当 origin + develop 主检出,假 swift、
#          假 scripts/build-app.sh),HOME 与 git 全局配置也指到临时目录。
# 反证:    VELA_TEST_SRC=<改坏的 .githooks 副本> 指定被测脚本来源,应当出现 FAIL。
# 生命期:  长期在仓库里;自己起的进程最长 sleep 60 秒自灭,退出时清掉。

if [ -z "${VELA_TEST_INNER:-}" ]; then
  self=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
  here=$(cd "$(dirname "$0")/../.." && pwd -P)/.build/tmp # 临时文件一律在所在检出里,拆 worktree 时一起删
  mkdir -p "$here" && tmp=$(mktemp -d "$here/vela-wt-test.XXXXXX") || exit 1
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
  ' -- "${VELA_TEST_LIMIT:-240}" sh "$self"
  rc=$?
  # 只清命令行或可执行文件带本次临时目录的进程。
  pkill -KILL -f "$tmp" 2>/dev/null
  rm -rf "$tmp"
  exit "$rc"
fi

T="$VELA_TEST_INNER"
SRC="${VELA_TEST_SRC:-$(cd "$(dirname "$0")/.." && pwd -P)}"

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
unset VELA_SKIP_TESTS VELA_ALLOW_DIRTY VELA_SKIP_PUSH VELA_SKIP_FRESHNESS VELA_HOOK_DEBUG
# 在重活队里跑本测试时,别让外层的位置与时限漏进来
unset VELA_QUEUE_TICKET VELA_SKIP_QUEUE VELA_QUEUE_PASS VELA_QUEUE_LIMIT VELA_QUEUE_RUN_LIMIT
mkdir -p "$T/home" "$T/bin"
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/home/gitconfig"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
# 会话里排队用的同名链接不带进来(queue-test.sh 单独测它)
PATH=$(printf %s "$PATH" | tr ':' '\n' | grep -v '/\.githooks/queue-bin$' | paste -sd: -)
export PATH="$T/bin:$PATH" VELA_LIMIT_GRACE=1
export VELA_RESOLVE_LIMIT=10 VELA_SWIFT_TEST_LIMIT=10 VELA_FETCH_LIMIT=10
export VELA_PUSH_LIMIT=10 VELA_BUILD_LIMIT=10 VELA_LSOF_LIMIT=20
export SWIFT_LOG="$T/swift.log" BUILD_LOG="$T/build.log" PUSH_LOG="$T/push.log"

cat >"$T/bin/swift" <<'FAKE'
#!/bin/sh
echo "$PWD: $*" >>"$SWIFT_LOG"
case "$1 $2" in
  "package resolve")
    case "${FAKE_RESOLVE:-ok}" in
      fail) exit 1 ;;
      half) [ ! -e .build/workspace-state.json ] || exit 1 ;;
    esac ;;
  "build --build-tests") [ "${FAKE_BUILD:-ok}" != fail ] || exit 1 ;;
  "test "*)
    case "${FAKE_TEST:-ok}" in
      fail) exit 1 ;;
      hang) exec sleep 30 ;;
      slow) echo in >>"$GATE_LOG"; sleep 0.5; echo out >>"$GATE_LOG"; exit 1 ;;
    esac ;;
esac
exit 0
FAKE
chmod +x "$T/bin/swift"

printf '#include <unistd.h>\nint main(void){sleep(60);return 0;}\n' >"$T/sleeper.c"
cc -o "$T/sleeper" "$T/sleeper.c" || { echo "cc 编译失败" >&2; exit 1; }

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
    echo "FAIL $case_name"; sed 's/^/   | /' "$T/out" 2>/dev/null | tail -n 12; fails=$((fails + 1)); fi
}
# 每个用例开头:确认要动的仓库 git 目录在临时目录下,否则整套立刻停。
begin() {
  finish
  case_name=$1
  case_ok=1
  cases=$((cases + 1))
  : >"$T/out"
  gd=$(git -C "${2:-$MAIN}" rev-parse --absolute-git-dir) || exit 2
  case "$gd" in "$T"/*) ;; *) echo "git 目录不在临时目录下: $gd" >&2; exit 2 ;; esac
}
run() { "$@" >"$T/out" 2>&1; rc=$?; }
has() { grep -qF -- "$1" "$T/out"; }
alive() { kill -0 "$1" 2>/dev/null; }

# make_repo <主检出路径> <origin 路径>
make_repo() {
  git init -q --bare "$2" && git init -q -b develop "$1" || exit 2
  mkdir -p "$1/.githooks" "$1/scripts"
  find "$SRC" -maxdepth 1 -type f -exec cp {} "$1/.githooks/" \;
  printf '.build/\n.worktree/\n' >"$1/.gitignore"
  echo '{"pins":[]}' >"$1/Package.resolved"
  echo base >"$1/app.txt"
  printf '#!/bin/sh\necho built >>"$BUILD_LOG"\n[ -z "${FAKE_BUILD_HOOK:-}" ] || sh "$FAKE_BUILD_HOOK"\n' >"$1/scripts/build-app.sh"
  chmod +x "$1/scripts/build-app.sh"
  git -C "$1" add -A && git -C "$1" commit -qm init && git -C "$1" branch main &&
    git -C "$1" remote add origin "$2" && git -C "$1" push -q origin develop main || exit 2
  printf '#!/bin/sh\ncat >>"%s"\n' "$PUSH_LOG" >"$2/hooks/post-receive"
  chmod +x "$2/hooks/post-receive"
  (cd "$1" && sh .githooks/install.sh >/dev/null) || exit 2
}

# fake_cache <主检出>:造带主检出绝对路径的依赖缓存。
fake_cache() {
  b="$1/.build"
  mkdir -p "$b/repositories/dep/objects/info" "$b/checkouts/dep/.git/objects/info" "$b/debug"
  printf '[remote "origin"]\n\turl = %s/repositories/dep\n' "$b" >"$b/checkouts/dep/.git/config"
  echo "$b/repositories/dep/objects" >"$b/checkouts/dep/.git/objects/info/alternates"
  printf '[core]\n\tbare = true\n' >"$b/repositories/dep/config"
  printf '{"path":"%s/checkouts/dep"}\n' "$b" >"$b/workspace-state.json"
  chmod 444 "$b/checkouts/dep/.git/objects/info/alternates"
  echo product >"$b/debug/product"
}

MAIN="$T/main"
ORIGIN="$T/origin.git"
make_repo "$MAIN" "$ORIGIN"
fake_cache "$MAIN"
origin_main=$(git -C "$ORIGIN" rev-parse main)
: >"$PUSH_LOG"

# ── limits ──
. "$MAIN/.githooks/limits.sh"

begin "limits: 正常时透传退出码与输出"
run vela_limit 5 "步骤甲" sh -c 'echo hello; exit 7'
check "退出码应为 7,实为 $rc" [ "$rc" = 7 ]
check "输出丢了" has hello

begin "limits: 超时返回 124、说明停在哪、子孙进程(含另立进程组、忽略 TERM)都没了"
cat >"$T/tree.sh" <<'TREE'
#!/bin/sh
sh -c 'sleep 30 & echo $! >"$1/grandchild"; wait' x "$1" &
echo $! >"$1/child"
perl -e 'setpgrp(0, 0); exec "sleep", "30"' &
echo $! >"$1/othergroup"
sh -c 'trap "" TERM; exec sleep 30' &
echo $! >"$1/stubborn"
wait
TREE
run vela_limit 2 "步骤乙" sh "$T/tree.sh" "$T"
check "退出码应为 124,实为 $rc" [ "$rc" = 124 ]
check "没说停在哪一步" has "停在:步骤乙"
sleep 0.3
for p in child grandchild othergroup stubborn; do
  check "$p 没记下进程号" [ -s "$T/$p" ]
  refute "$p 还活着" alive "$(cat "$T/$p" 2>/dev/null || echo 999999)"
done

# ── setup ──
add_wt() { git -C "$1" worktree add -q -b "feature/$2" "$1/.worktree/$2" develop || exit 2; }

# setup_case <标题> <主检出>
setup_case() {
  begin "$1" "$2"
  add_wt "$2" s1
  w="$2/.worktree/s1"
  before=$(find "$2/.build" -type f -exec cksum {} + | sort)
  run sh "$2/.githooks/worktree-setup.sh" "$w"
  check "setup 失败 rc=$rc" [ "$rc" = 0 ]
  check "没走克隆" has "克隆主检出缓存"
  refute "worktree 缓存里还有主检出 .build 路径" grep -rqF -- "$2/.build" "$w/.build"
  check "config 没改写成自己的路径" grep -qF -- "$w/.build/repositories/dep" "$w/.build/checkouts/dep/.git/config"
  check "alternates 没改写" grep -qF -- "$w/.build/repositories/dep/objects" "$w/.build/checkouts/dep/.git/objects/info/alternates"
  refute "编译产物不该克隆" [ -e "$w/.build/debug" ]
  check "主检出缓存被改了" [ "$(find "$2/.build" -type f -exec cksum {} + | sort)" = "$before" ]
}

setup_case "setup: 克隆后没有指向主检出 .build 的路径" "$MAIN"

begin "setup: 重复跑幂等"
w="$MAIN/.worktree/s1"
before=$(find "$w/.build" -type f -exec cksum {} + | sort)
run sh "$MAIN/.githooks/worktree-setup.sh" "$w"
check "第二次失败 rc=$rc" [ "$rc" = 0 ]
check "应沿用已有缓存" has "沿用已有缓存"
check "缓存内容变了" [ "$(find "$w/.build" -type f -exec cksum {} + | sort)" = "$before" ]

begin "setup: Package.resolved 不一致时不克隆"
add_wt "$MAIN" s2
echo '{"pins":[1]}' >"$MAIN/.worktree/s2/Package.resolved"
run sh "$MAIN/.githooks/worktree-setup.sh" "$MAIN/.worktree/s2"
check "rc=$rc" [ "$rc" = 0 ]
check "应是冷装" has "冷装"
refute "不该有克隆出来的缓存" [ -e "$MAIN/.worktree/s2/.build/repositories" ]

begin "setup: 拒绝主检出与非本仓库路径"
mkdir -p "$T/elsewhere"
for bad in "$MAIN" "$T/elsewhere" "$T/nonexistent" ""; do
  : >"$SWIFT_LOG"
  run sh "$MAIN/.githooks/worktree-setup.sh" "$bad"
  check "应拒绝 '$bad'" [ "$rc" != 0 ]
  refute "对 '$bad' 仍调了 swift" [ -s "$SWIFT_LOG" ]
done

WEIRD="$T/od d [x](y)+.*^/main"
mkdir -p "${WEIRD%/main}"
make_repo "$WEIRD" "$T/weird-origin.git"
fake_cache "$WEIRD"
: >"$PUSH_LOG"
setup_case "setup: 路径含空格和正则特殊字符" "$WEIRD"

begin "setup: 克隆到半成品时清掉冷装一次"
add_wt "$MAIN" s3
w="$MAIN/.worktree/s3"
: >"$SWIFT_LOG"
run env FAKE_RESOLVE=half sh "$MAIN/.githooks/worktree-setup.sh" "$w"
check "rc=$rc" [ "$rc" = 0 ]
check "没冷装" has "克隆失败后冷装"
check "应正好 resolve 两次" [ "$(grep -c 'package resolve' "$SWIFT_LOG")" = 2 ]
refute "标记没删" [ -e "$w/.build/.vela-cloned" ]

begin "setup: 上次克隆后没成功过,重跑按克隆处理"
add_wt "$MAIN" s4
w="$MAIN/.worktree/s4"
mkdir -p "$w/.build/checkouts" && echo '{}' >"$w/.build/workspace-state.json" && : >"$w/.build/.vela-cloned"
run env FAKE_RESOLVE=half sh "$MAIN/.githooks/worktree-setup.sh" "$w"
check "rc=$rc" [ "$rc" = 0 ]
check "没冷装" has "克隆失败后冷装"

begin "git feat: resolve 失败时仍成功且 worktree 保留"
run env FAKE_RESOLVE=fail git -C "$MAIN" feat noresolve
check "rc=$rc" [ "$rc" = 0 ]
check "worktree 没了" [ -d "$MAIN/.worktree/noresolve" ]
check "没提示依赖没装好" has "依赖没装好"

# ── teardown ──
begin "teardown: 只杀从本 worktree .build/ 启动的进程,删产物,主检出完好"
add_wt "$MAIN" t1
add_wt "$MAIN" t2
for w in t1 t2; do
  mkdir -p "$MAIN/.worktree/$w/.build/debug" "$MAIN/.worktree/$w/android/app/build"
  cp "$T/sleeper" "$MAIN/.worktree/$w/.build/debug/sleeper"
done
# 放在命令替换里起:不是本 shell 的子进程,被杀后不留僵尸,也不打印作业消息
spawn() { "$@" >/dev/null 2>&1 & echo $!; }
mine=$(spawn "$MAIN/.worktree/t1/.build/debug/sleeper")
other=$(spawn "$MAIN/.worktree/t2/.build/debug/sleeper")
mention=$(spawn "$T/sleeper" "$MAIN/.worktree/t1/.build/debug/sleeper")
sleep 0.5
run sh "$MAIN/.githooks/worktree-teardown.sh" "$MAIN/.worktree/t1"
sleep 0.3
check "rc=$rc" [ "$rc" = 0 ]
refute "本 worktree 的进程还活着" alive "$mine"
check "误杀了别的 worktree 的进程" alive "$other"
check "误杀了只是命令行带路径的进程" alive "$mention"
refute ".build 没删" [ -e "$MAIN/.worktree/t1/.build" ]
refute "android 产物没删" [ -e "$MAIN/.worktree/t1/android/app/build" ]
check "别的 worktree 产物被删" [ -e "$MAIN/.worktree/t2/.build/debug/sleeper" ]
check "主检出 .build 坏了" [ -f "$MAIN/.build/debug/product" ]
kill "$mine" "$other" "$mention" 2>/dev/null

begin "teardown: 拒绝主检出"
run sh "$MAIN/.githooks/worktree-teardown.sh" "$MAIN"
check "应拒绝" [ "$rc" != 0 ]
check "主检出 .build 被删" [ -f "$MAIN/.build/debug/product" ]

# ── feat-done ──
# mkfeat <名字>:开工并提交一笔
mkfeat() {
  (cd "$MAIN" && git feat "$1") >"$T/out" 2>&1 || { fail "git feat $1 失败"; return 1; }
  echo "$1" >"$MAIN/.worktree/$1/$1.txt"
  git -C "$MAIN/.worktree/$1" add -A && git -C "$MAIN/.worktree/$1" commit -qm "$1" || fail "提交失败"
}
feat_done() { (cd "$MAIN" && git feat-done "$@"); }
lock="$MAIN/.git/vela-feat-done.lock"
head_of() { git -C "$1" rev-parse develop; }
lock_free() {
  perl -e 'use Fcntl ":flock"; open(my $f, ">>", $ARGV[0]) or die; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' -- "$lock"
}
not_merged() {
  check "应中止,rc=$rc" [ "$rc" != 0 ]
  check "develop 变了(合并了)" [ "$(head_of "$MAIN")" = "$dev" ]
  check "worktree 没了" [ -d "$MAIN/.worktree/$1" ]
  check "锁没释放" lock_free
}

begin "feat-done: 已修改未提交时中止"
mkfeat d1
dev=$(head_of "$MAIN")
echo more >>"$MAIN/.worktree/d1/app.txt"
run feat_done d1
not_merged d1
check "没说明原因" has "未提交或未跟踪"

begin "feat-done: 有未跟踪文件时中止"
git -C "$MAIN/.worktree/d1" checkout -q -- app.txt
echo new >"$MAIN/.worktree/d1/untracked.txt"
run feat_done d1
not_merged d1
check "没列出未跟踪文件" has untracked.txt
rm "$MAIN/.worktree/d1/untracked.txt"

begin "feat-done: 测试失败不合并"
: >"$SWIFT_LOG"
run env FAKE_TEST=fail sh -c 'cd "$1" && git feat-done d1' x "$MAIN"
not_merged d1
check "没跑 swift test" grep -q ": test" "$SWIFT_LOG"
check "没说为什么全部跑" has "跑全部 Swift 测试:还没有编译索引"

begin "feat-done: 测试编译不过不合并"
: >"$SWIFT_LOG"
run env FAKE_BUILD=fail sh -c 'cd "$1" && git feat-done d1' x "$MAIN"
not_merged d1
check "没说编译没过" has "编译没过"
refute "编译没过还去跑测试" grep -q ": test" "$SWIFT_LOG"

begin "feat-done: 测试超时不合并"
run env FAKE_TEST=hang VELA_SWIFT_TEST_LIMIT=1 sh -c 'cd "$1" && git feat-done d1' x "$MAIN"
not_merged d1
check "没说停在哪" has "停在:swift test"

# hold_lock:另一个收尾占着合并锁,最多 30 秒
hold_lock() {
  rm -f "$lock.ready"
  perl -e 'use Fcntl ":flock"; open(my $f, ">", $ARGV[0]) or die; flock($f, LOCK_EX) or die; print {$f} "$$\n"; close STDOUT; open(my $r, ">", "$ARGV[0].ready"); sleep 30' -- "$lock" >/dev/null 2>&1 &
  holder=$!
  n=0
  while [ ! -e "$lock.ready" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
}
# wait_for <文字> <文件>:最多等 20 秒
wait_for() {
  n=0
  until grep -qF -- "$1" "$2" 2>/dev/null; do n=$((n + 1)); [ "$n" -lt 200 ] || return 1; sleep 0.1; done
}

begin "feat-done: 合并锁被占用时照样过测试门禁,等到上限才停"
hold_lock
run env VELA_MERGE_WAIT=1 sh -c 'cd "$1" && git feat-done d1' x "$MAIN"
check "应按 75 退出,rc=$rc" [ "$rc" = 75 ]
check "没先跑测试" has "测试门禁:在 worktree"
check "没说停在哪" has "等到上限了(1 秒)"
check "develop 变了" [ "$(head_of "$MAIN")" = "$dev" ]
kill "$holder"
wait "$holder" 2>/dev/null

begin "feat-done: 等锁时分支又有新提交就不合并(没测过)"
hold_lock
(cd "$MAIN" && exec git feat-done d1) >"$T/late" 2>&1 &
late=$!
wait_for "正在合并" "$T/late" || fail "没在等锁"
git -C "$MAIN/.worktree/d1" commit -q --allow-empty -m late
kill "$holder"
wait "$holder" 2>/dev/null
wait "$late" && fail "应失败"
check "没说原因" grep -q "测完之后又变了" "$T/late"
check "develop 变了" [ "$(head_of "$MAIN")" = "$dev" ]

begin "feat-done: 锁放出来就接着合并"
mkfeat d0
hold_lock
(cd "$MAIN" && exec env VELA_SKIP_PUSH=1 git feat-done d0) >"$T/late" 2>&1 &
late=$!
wait_for "正在合并" "$T/late" || fail "没在等锁"
kill "$holder"
wait "$holder" 2>/dev/null
wait "$late" || fail "没合并成: $(tail -n 3 "$T/late")"
check "没合并" git -C "$MAIN" cat-file -e develop:d0.txt
dev=$(head_of "$MAIN")

begin "feat-done: 同时起 5 个,依次进测试门禁、互不重叠"
pids=""
: >"$T/gate.log"
for i in 1 2 3 4 5; do
  (cd "$MAIN" && GATE_LOG="$T/gate.log" FAKE_TEST=slow git feat-done d1) >"$T/race.$i" 2>&1 &
  pids="$pids $!"
done
for p in $pids; do wait "$p" 2>/dev/null; done
check "应 5 个都进了测试门禁" [ "$(grep -l '测试门禁:在 worktree' "$T"/race.[1-5] | wc -l | tr -d ' ')" = 5 ]
check "测试重叠了: $(tr '\n' ' ' <"$T/gate.log")" awk 'NR % 2 == 1 && $0 != "in" || NR % 2 == 0 && $0 != "out" { bad = 1 } END { exit bad || NR != 10 }' "$T/gate.log"
refute "撞上了收尾锁" grep -q '另一个收尾正在跑' "$T"/race.[1-5]
check "develop 变了" [ "$(head_of "$MAIN")" = "$dev" ]
check "锁没释放" lock_free

begin "feat-done: 上个进程死后留下的锁文件不挡路;成功后合并、清理、放锁、推送、部署"
echo 999999 >"$lock"
printf 'ps -axo command= >"%s"\n' "$T/ps.txt" >"$T/ps.sh"
: >"$BUILD_LOG"
run env FAKE_BUILD_HOOK="$T/ps.sh" sh -c 'cd "$1" && git feat-done d1' x "$MAIN"
check "rc=$rc" [ "$rc" = 0 ]
check "进队时没带收尾宽限" grep -q "queue.pl --limit 10800 --grace 30 " "$T/ps.txt"
check "没合并" git -C "$MAIN" cat-file -e develop:d1.txt
refute "worktree 还在" [ -e "$MAIN/.worktree/d1" ]
refute "分支还在" git -C "$MAIN" show-ref --verify refs/heads/feature/d1
check "锁没释放" lock_free
check "origin/develop 不等于本地" [ "$(head_of "$ORIGIN")" = "$(head_of "$MAIN")" ]
check "没调用部署脚本" grep -q built "$BUILD_LOG"

begin "feat-done: VELA_SKIP_PUSH=1 合并但不推"
mkfeat d2
remote=$(head_of "$ORIGIN")
run env VELA_SKIP_PUSH=1 sh -c 'cd "$1" && git feat-done d2' x "$MAIN"
check "rc=$rc" [ "$rc" = 0 ]
check "没合并" git -C "$MAIN" cat-file -e develop:d2.txt
check "远端被推了" [ "$(head_of "$ORIGIN")" = "$remote" ]

begin "feat-done: 远端有新提交时不推,但合并成功"
mkfeat d3
git clone -q -b develop "$ORIGIN" "$T/other" && echo r >"$T/other/remote.txt" &&
  git -C "$T/other" add -A && git -C "$T/other" commit -qm remote &&
  git -C "$T/other" push -q origin develop || fail "造远端提交失败"
remote=$(head_of "$ORIGIN")
# 开工在前、远端前进在后
run feat_done d3
check "rc=$rc" [ "$rc" = 0 ]
check "没合并" git -C "$MAIN" cat-file -e develop:d3.txt
check "远端被改了" [ "$(head_of "$ORIGIN")" = "$remote" ]
check "没提示没推送" has "没推送"

begin "feat-done: 只恢复自己的 stash,别的会话的条目不动"
git -C "$MAIN" pull -q --no-rebase origin develop || fail "同步远端失败"
mkfeat s1stash
echo other >>"$MAIN/app.txt" && git -C "$MAIN" stash push -qm other-before
echo mine >>"$MAIN/app.txt"
# 合并途中别的会话又压了一条,自己的那条不再是 stash@{0}
printf 'cd "%s" && echo other2 >>app.txt && git stash push -qm other-during\n' "$MAIN" >"$T/hook.sh"
run env VELA_SKIP_PUSH=1 FAKE_BUILD_HOOK="$T/hook.sh" sh -c 'cd "$1" && git feat-done s1stash' x "$MAIN"
check "rc=$rc" [ "$rc" = 0 ]
check "自己的改动没恢复" grep -qx mine "$MAIN/app.txt"
refute "别人的改动被恢复进来了" grep -q other "$MAIN/app.txt"
check "别人的条目应还剩 2 条" [ "$(git -C "$MAIN" stash list | grep -c other-)" = 2 ]
refute "自己的条目没删" sh -c 'git -C "$1" stash list | grep -q auto-stash' x "$MAIN"

begin "feat-done: 部署途中收到 TERM,改动已恢复"
git -C "$MAIN" checkout -q -- app.txt && git -C "$MAIN" stash clear
mkfeat s2stash
echo mine >>"$MAIN/app.txt"
printf 'kill -TERM "$(cat "%s")"\n' "$lock" >"$T/hook.sh"
run env FAKE_BUILD_HOOK="$T/hook.sh" sh -c 'cd "$1" && git feat-done s2stash' x "$MAIN"
check "应按信号退出,rc=$rc" [ "$rc" = 143 ]
check "改动没恢复" grep -qx mine "$MAIN/app.txt"
check "stash 里还有残留" [ -z "$(git -C "$MAIN" stash list)" ]
check "锁没释放" lock_free

begin "feat-done: 部署途中连 git merge 一起被打断,不留合并残留,重跑能补完"
git -C "$MAIN" checkout -q -- app.txt
mkfeat s5stash
echo mine >>"$MAIN/app.txt"
# 不用 pgrep:macOS 的 pgrep 默认不列自己的上级进程,而 git merge 正是上级
printf 'p=$(cat "%s"); kill -TERM $(ps -axo pid=,ppid= | awk -v p="$p" "\\$2==p{print \\$1}") "$p"\n' "$lock" >"$T/hook.sh"
run env FAKE_BUILD_HOOK="$T/hook.sh" sh -c 'cd "$1" && git feat-done s5stash' x "$MAIN"
check "应按信号退出,rc=$rc" [ "$rc" = 143 ]
check "没走到残留清理" has "构建被打断"
check "合并没完成" git -C "$MAIN" cat-file -e develop:s5stash.txt
refute "MERGE_HEAD 还在" git -C "$MAIN" rev-parse -q --verify MERGE_HEAD
check "改动没恢复" grep -qx mine "$MAIN/app.txt"
check "stash 里还有残留" [ -z "$(git -C "$MAIN" stash list)" ]
run feat_done s5stash
check "重跑没成,rc=$rc" [ "$rc" = 0 ]
refute "worktree 还在" [ -e "$MAIN/.worktree/s5stash" ]
check "没推送" [ "$(head_of "$ORIGIN")" = "$(head_of "$MAIN")" ]

begin "feat-done: 合并停在冲突时不叠改动,提示 stash SHA"
git -C "$MAIN" checkout -q -- app.txt
mkfeat s3stash
echo theirs >"$MAIN/.worktree/s3stash/app.txt"
git -C "$MAIN/.worktree/s3stash" commit -qam theirs
# 让 develop 也改同一个文件,制造冲突
add_wt "$MAIN" s4stash
echo ours >"$MAIN/.worktree/s4stash/app.txt"
git -C "$MAIN/.worktree/s4stash" commit -qam ours
git -C "$MAIN" merge -q --no-ff feature/s4stash -m "Merge feature/s4stash into develop" >/dev/null 2>&1 || fail "造冲突基底失败"
echo dirty >>"$MAIN/s2stash.txt"
run feat_done s3stash
check "应失败" [ "$rc" != 0 ]
sha=$(git -C "$MAIN" rev-parse stash@{0})
check "没提示 SHA" has "stash apply $sha"
refute "改动被叠到冲突上了" grep -qx dirty "$MAIN/s2stash.txt"
# 冲突还没解决就重跑:不能把合并了一半的内容当未提交改动收走
echo solving >"$MAIN/app.txt"
stashes=$(git -C "$MAIN" stash list | wc -l)
run feat_done s3stash
check "应中止" [ "$rc" != 0 ]
check "没说主检出停在合并上" has "停在一次没做完的合并上"
check "合并状态丢了" git -C "$MAIN" rev-parse -q --verify MERGE_HEAD
check "解了一半的冲突被动了" grep -qx solving "$MAIN/app.txt"
check "多出了 stash" [ "$(git -C "$MAIN" stash list | wc -l)" = "$stashes" ]
git -C "$MAIN" merge --abort
git -C "$MAIN" stash drop -q

begin "feat-done: 合并被钩子拒绝时撤回,主检出回到原样"
mkfeat r1
dev=$(head_of "$MAIN")
echo mine >>"$MAIN/app.txt"
printf '#!/bin/sh\nexit 1\n' >"$MAIN/.git/hooks/commit-msg"
run env VELA_SKIP_FRESHNESS=1 sh -c 'cd "$1" && git feat-done r1' x "$MAIN"
check "应失败" [ "$rc" != 0 ]
check "develop 变了" [ "$(head_of "$MAIN")" = "$dev" ]
refute "MERGE_HEAD 还在" git -C "$MAIN" rev-parse -q --verify MERGE_HEAD
check "主检出应只剩自己的改动" [ "$(git -C "$MAIN" status --porcelain)" = " M app.txt" ]
check "自己的改动没恢复" grep -qx mine "$MAIN/app.txt"
check "分支没了" git -C "$MAIN" show-ref --verify refs/heads/feature/r1
check "stash 里还有残留" [ -z "$(git -C "$MAIN" stash list)" ]
git -C "$MAIN" checkout -q -- app.txt

begin "feat-done: 安装的副本过期时重装后接着跑,不用重敲"
run feat_done r1
check "rc=$rc" [ "$rc" = 0 ]
check "没说重装" has "已重装"
check "没合并" git -C "$MAIN" cat-file -e develop:r1.txt
check "commit-msg 没换回来" cmp "$MAIN/.githooks/commit-msg" "$MAIN/.git/hooks/commit-msg"

begin "feat-done: 分支改了收尾脚本与钩子自己,一次合并完并部署"
mkfeat h1
for f in feat-done.sh commit-msg post-merge pre-commit; do echo '# changed' >>"$MAIN/.worktree/h1/.githooks/$f"; done
git -C "$MAIN/.worktree/h1" commit -qam hooks || fail "造提交失败"
: >"$BUILD_LOG"
run feat_done h1
check "rc=$rc" [ "$rc" = 0 ]
check "没合并" git -C "$MAIN" cat-file -e develop:h1.txt
refute "MERGE_HEAD 还在" git -C "$MAIN" rev-parse -q --verify MERGE_HEAD
check "没部署" grep -q built "$BUILD_LOG"
check "主检出不干净" [ -z "$(git -C "$MAIN" status --porcelain)" ]
for f in commit-msg post-merge pre-commit; do check "$f 没装上新版" cmp "$MAIN/.githooks/$f" "$MAIN/.git/hooks/$f"; done
check "feat-done 没装上新版" cmp "$MAIN/.githooks/feat-done.sh" "$MAIN/.git/vela-bin/feat-done.sh"

begin "自检:重装之后还是对不上就中止,不来回重跑"
printf '#!/bin/sh\nexit 0\n' >"$T/noinstall" && cp "$MAIN/.githooks/install.sh" "$T/install.keep"
cp "$T/noinstall" "$MAIN/.githooks/install.sh"
echo '# stale' >>"$MAIN/.git/vela-bin/feat-gc.sh"
run sh -c 'cd "$1" && git feat-gc' x "$MAIN"
check "应中止" [ "$rc" != 0 ]
check "没说原因" has "重装之后还是不一致"
cp "$T/install.keep" "$MAIN/.githooks/install.sh"

begin "推送: 从头到尾只推过 develop,origin/main 未动"
check "origin/main 变了" [ "$(git -C "$ORIGIN" rev-parse main)" = "$origin_main" ]
check "一次推送都没记到" [ -s "$PUSH_LOG" ]
refute "推过别的引用" grep -v ' refs/heads/develop$' "$PUSH_LOG"

# ── lint 门禁 ──
. "$(dirname "$0")/lint-cases.sh"
. "$(dirname "$0")/kotlin-lint-cases.sh"

finish
echo "── $cases 个用例,失败 $fails"
[ "$fails" = 0 ]
