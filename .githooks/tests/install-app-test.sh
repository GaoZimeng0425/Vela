#!/bin/sh
# scripts/install-app.sh 的用例:忙的时候不打断、忙完才换、新构建顶掉旧的、到上限不换。
# 跑法: sh .githooks/tests/install-app-test.sh(约 15 秒,每段等待最多 10 秒)
# 隔离: 全在临时目录里,HOME 也指过去;pgrep、pkill、osascript、open 是假的,不碰真的 Vela。
set -u
here=$(cd "$(dirname "$0")/../.." && pwd -P)
mkdir -p "$here/.build/tmp"
T=$(mktemp -d "$here/.build/tmp/install-app.XXXXXX") || exit 1
trap 'kill "$(cat "$T/repo/.build/install/waiter.pid" 2>/dev/null)" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/repo/scripts" "$T/bin" "$T/home/.vela/sessions"
cp "$here/scripts/install-app.sh" "$T/repo/scripts/"
export HOME="$T/home" VELA_INSTALL_PATH="$T/Applications/Vela.app" VELA_INSTALL_POLL=0.2 RUNNING="$T/running"
mkdir -p "$T/Applications"
printf '#!/bin/sh\n[ -e "$RUNNING" ]\n' >"$T/bin/pgrep"
printf '#!/bin/sh\nrm -f "$RUNNING"\n' >"$T/bin/osascript"
cp "$T/bin/osascript" "$T/bin/pkill"
printf '#!/bin/sh\n: >"$RUNNING"\n' >"$T/bin/open"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"
session="$HOME/.vela/sessions/a.jsonl"
failed=0

build() { rm -rf "$T/built.app"; mkdir -p "$T/built.app/Contents/MacOS"; cp "$T/bin/open" "$T/built.app/Contents/MacOS/Vela"; echo "$1" >"$T/built.app/version"; "$T/repo/scripts/install-app.sh" "$T/built.app" >"$T/out" 2>&1; }
installed() { cat "$VELA_INSTALL_PATH/version" 2>/dev/null; }
start() { echo '{"type":"turn\/start"}' >>"$session"; }
finish() { echo '{"type":"turn/end"}' >>"$session"; }
expect() { # <说明> <版本>:最多等 10 秒
  n=0
  while [ "$(installed)" != "$2" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  if [ "$(installed)" = "$2" ]; then echo "✅ $1"; else echo "❌ $1:装着的是「$(installed)」,应是「$2」"; cat "$T/out"; failed=1; fi
}

: >"$RUNNING"
build 1
expect "闲着:当场换上" 1

start
build 2
sleep 1
expect "有一轮在跑:不换" 1
build 3
finish
expect "做完了:换上最新的那一版" 3
[ -e "$RUNNING" ] || { echo "❌ 换完没启动"; failed=1; }

start
VELA_INSTALL_WAIT=1 build 4
sleep 3
expect "等到上限:不换" 3
finish
sleep 1
expect "到上限后自己退出了,之后也不换" 3

start
build 5
rm -rf "$T/repo/.build/install/Vela.app"
finish
sleep 1
expect "等的时候新版被清掉:旧的留着" 3
[ -e "$RUNNING" ] || { echo "❌ 没换却把 Vela 关了"; failed=1; }
exit "$failed"
