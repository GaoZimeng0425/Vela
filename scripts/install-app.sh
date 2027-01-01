#!/bin/zsh
# 把构建好的 Vela.app 装到 /Applications 并重启。Vela 正在做事时不打断它:新版先放着,后台等它做完再换。
# 用法: scripts/install-app.sh <Vela.app>      由 scripts/build-app.sh 调用
#       scripts/install-app.sh --wait          只给自己在后台用
# 后台那个最多等 6 小时,到点不换、自己退出,等下次合并再换;来了更新的构建,旧的那个先停掉。同时只有一个在等
set -euo pipefail

SELF="${0:A}"
ROOT="${SELF:h:h}"
INSTALL_PATH="${VELA_INSTALL_PATH:-/Applications/Vela.app}"
WORK="$ROOT/.build/install"
STAGED="$WORK/Vela.app"
PID_FILE="$WORK/waiter.pid"
LOG="$WORK/waiter.log"
POLL="${VELA_INSTALL_POLL:-5}"
WAIT_LIMIT="${VELA_INSTALL_WAIT:-21600}"

# 有一轮对话或任务正在跑:重启会把它拦腰停掉,也不会自己接着做。看最近 40 分钟写过的会话记录,
# 最后一个轮标记是「开轮」的就是在跑。40 分钟:停在审批卡上时不写记录,卡最多等 30 分钟
turn_running() {
  local log
  for log in "$HOME"/.vela/sessions/*.jsonl(Nmm-40); do
    # 记录里的斜杠可能写成 \/
    [[ "$(grep -oE '"type":"turn[\]?/(start|end)"' "$log" | tail -1)" == *start* ]] && return 0
  done
  return 1
}

busy() { pgrep -x Vela >/dev/null && turn_running; }

install_now() {
  # 等的时候 .build 可能被清掉:没有新版就什么都不动
  if [ ! -x "$STAGED/Contents/MacOS/Vela" ]; then
    echo "✋ 放着的新版不见了($STAGED),没换,Vela 照常开着。再跑一次 scripts/build-app.sh" >&2
    return 1
  fi
  # 换到一半不能停:停了 /Applications 里就没有能用的 Vela 了
  trap '' TERM INT HUP
  echo "==> 退出正在运行的 Vela"
  osascript -e 'tell application id "com.gaozimeng.vela" to quit' 2>/dev/null || true
  # 等它自己退完:退出时要先收掉还在跑的脚本命令(不理终止信号的满 1 秒才强杀)、写完记忆。
  # 最多等 8 秒,到点还在就强行结束
  local waited=0
  while pgrep -x Vela >/dev/null && [ "$waited" -lt 40 ]; do
    sleep 0.2
    waited=$((waited + 1))
  done
  if pgrep -x Vela >/dev/null; then
    echo "等了 8 秒 Vela 还没退完,强行结束"
    pkill -x Vela 2>/dev/null || true
  fi

  echo "==> 安装到 $INSTALL_PATH"
  # 旧版先挪开,新版放不进去就挪回来
  local previous="$INSTALL_PATH.previous"
  rm -rf "$previous"
  [ ! -e "$INSTALL_PATH" ] || mv "$INSTALL_PATH" "$previous"
  if ! mv "$STAGED" "$INSTALL_PATH"; then
    echo "✋ 新版放不进去,换回旧版" >&2
    rm -rf "$INSTALL_PATH"
    [ ! -e "$previous" ] || mv "$previous" "$INSTALL_PATH"
    open "$INSTALL_PATH" || true
    return 1
  fi
  rm -rf "$previous"

  echo "==> 启动"
  # 机器很忙时 open 会报 -600 打不开,隔几秒再试,最多 5 次
  local tries=1
  until open "$INSTALL_PATH"; do
    if [ "$tries" -ge 5 ]; then
      echo "✋ 装好了,但试了 5 次都没能启动,请手动打开 $INSTALL_PATH" >&2
      return 1
    fi
    tries=$((tries + 1))
    sleep 3
  done
  echo "完成: $INSTALL_PATH(换签名身份后首次启动要重新授权一遍,钥匙串也会再问一次;此后重新构建不再丢)"
}

# 上一个还在等的先停掉。它正好在换就等它换完,最多 60 秒
stop_waiter() {
  local old waited=0
  old="$(cat "$PID_FILE" 2>/dev/null || true)"
  [ -n "$old" ] && [[ "$(ps -o command= -p "$old" 2>/dev/null)" == *install-app.sh* ]] || return 0
  kill "$old" 2>/dev/null || true
  while kill -0 "$old" 2>/dev/null; do
    if [ "$waited" -ge 600 ]; then
      echo "✋ 等到上限了(60 秒),停在:上一次安装还没做完。这次没装,过一会儿再跑 scripts/build-app.sh" >&2
      exit 1
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
}

if [ "${1:-}" = "--wait" ]; then
  echo $$ >"$PID_FILE"
  echo "$(date '+%F %T') 开始等 Vela 做完手上的事"
  started=$SECONDS
  while busy; do
    if [ $((SECONDS - started)) -ge "$WAIT_LIMIT" ]; then
      echo "$(date '+%F %T') 等到上限了($WAIT_LIMIT 秒),停在:Vela 一直在做事。没换新版,下次合并再换"
      exit 0
    fi
    sleep "$POLL"
  done
  echo "$(date '+%F %T') 做完了,换新版"
  install_now
  exit 0
fi

APP="${1:?用法: scripts/install-app.sh <Vela.app>}"
mkdir -p "$WORK"
stop_waiter
rm -rf "$STAGED"
cp -R "$APP" "$STAGED"

if ! busy; then
  install_now
  exit 0
fi
# 另起一个会话、关掉继承来的句柄:合并脚本收尾时不会连它一起停,它也不会占着合并的锁
perl -MPOSIX -e 'fork and exit; POSIX::setsid(); POSIX::close($_) for 3 .. 63; exec @ARGV or die' \
  "$SELF" --wait </dev/null >"$LOG" 2>&1
echo "==> Vela 正在做事,不打断它:新版先放着,等它做完自动换上(最多等 $((WAIT_LIMIT / 3600)) 小时,记录在 $LOG)"
