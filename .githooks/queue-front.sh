#!/bin/sh
# queue-bin/ 里 swift、timeout、gtimeout 三个链接都指到这里:找到 PATH 上真正的那个命令,
# 用不着排队就直接换成它;可能是重活的交给 queue.pl 细判(规则在 queue-heavy.pl,这里只许放宽)。
#
# 为什么不全在 perl 里做:perl 进程不排队、原地换成真命令时,停在内核的 exec 里收不掉,全机的 ps
# 跟着卡住(2026-12-26 两次,各二十到四十分钟;原因没查明,queue.pl 里因此也不留原地 exec)。
#
# 只用 shell 自带的命令,不起子进程、不碰信号与定时器:外面用 alarm+exec 套的时限原样留给真命令。
# 变量都带前缀:同名的环境变量会被改掉再传给真命令。
vela_front_name=${0##*/}
vela_front_real=
set -f
IFS=:
for vela_front_dir in $PATH; do
  case "$vela_front_dir" in '' | */.githooks/queue-bin | */.githooks/queue-bin/*) continue ;; esac
  if [ -f "$vela_front_dir/$vela_front_name" ] && [ -x "$vela_front_dir/$vela_front_name" ]; then
    vela_front_real=$vela_front_dir/$vela_front_name
    break
  fi
done
unset IFS
set +f
if [ -z "$vela_front_real" ]; then
  if [ "$vela_front_name" != swift ]; then
    echo "✋ PATH 上找不到 $vela_front_name" >&2
    exit 127
  fi
  vela_front_real=/usr/bin/swift
fi

case "$vela_front_name $*" in
  swift\ *build* | swift\ *test* | *timeout\ *swift* | *timeout\ *gradlew* | *timeout\ *feat-*)
    if [ "${VELA_SKIP_QUEUE:-}" != 1 ] && [ -f "${0%/*}/../queue.pl" ] &&
      { [ -z "${VELA_QUEUE_TICKET:-}" ] || [ ! -e "$VELA_QUEUE_TICKET" ]; }; then
      exec perl "${0%/*}/../queue.pl" "$vela_front_real" "$@"
    fi
    ;;
esac
exec "$vela_front_real" "$@"
