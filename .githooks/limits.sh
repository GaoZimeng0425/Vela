#!/bin/sh
# 流程脚本的公共小函数 — 被 feat.sh、feat-done.sh、post-merge、worktree-setup.sh、
# worktree-teardown.sh source。同 change-plan.sh:本文件不被 install.sh 复制,
# 从主检出的源目录读取,所以永远跟着 develop 走。
#
# vela_limit <秒> <说明> 命令…
#   给一条外部命令(不能是 shell 函数)套总时限。macOS 不带 timeout,用 perl。
#   子进程放进自己的进程组,stdin 接 /dev/null(没人值守,问话就该立刻失败)。
#   到点先 TERM 整组,宽限几秒(VELA_LIMIT_GRACE,默认 5)后 KILL,返回 124,
#   并在 stderr 说停在哪一步。平时原样返回子进程退出码。
#   收到 INT/TERM/HUP 转给子进程,然后自己也按同一信号退出,外层 sh 才会跟着停。
#   进来时 HUP 已经是忽略的(nohup)就不接手,子进程也保持忽略。
#   queue.pl 另传两个只用一次的变量,读走就删,里层的 vela_limit 看不到:
#     VELA_LIMIT_GRACE_ONCE  只给这一层的宽限秒数,优先于 VELA_LIMIT_GRACE。
#     VELA_LIMIT_OWNER       起它的排队脚本的票文件。主人活着就一直持有它的 flock;锁拿得到或文件没了,
#                            就是主人没了(被 kill -9,位置已经放出),当收到 TERM。
#   SwiftPM 起的子进程另立进程组,只发给组会漏,所以连后代一起发;
#   Gradle 守护进程除外(别的 worktree 可能在用)。
#   找后代要用 ps,最多等 3 秒(机器起新程序被系统挡住时它不返回),没答上来只发给那一组。
#
# vela_queued
#   这会儿用不着去排队(.githooks/queue.pl)时返回 0:外层已经占着位置,或指定了不排。
#   只认票文件还在 — 环境变量可能漏给常驻进程。
#
# vela_worktree_path <仓库内任一目录> <路径>
#   路径是本仓库 git worktree list 里的、且不是主检出时输出它的真实路径,否则返回 1。

vela_limit() {
  perl -e '
    use strict;
    use warnings;
    use POSIX qw(:sys_wait_h);
    use Fcntl qw(:flock);
    use Time::HiRes qw(time sleep);

    my ($secs, $desc, @cmd) = @ARGV;
    unless (@cmd && $secs =~ /\A[1-9][0-9]*\z/) {
      print STDERR "✋ vela_limit: 用法 <正整数秒> <说明> 命令…\n";
      exit 2;
    }
    my $once = delete $ENV{VELA_LIMIT_GRACE_ONCE};
    my $grace = $once // $ENV{VELA_LIMIT_GRACE};
    $grace = 5 unless defined $grace && $grace =~ /\A[0-9]+\z/;
    my $owner = delete $ENV{VELA_LIMIT_OWNER};
    undef $owner unless defined $owner && $owner ne "";

    my $got;
    my @caught = grep { $_ ne "HUP" || ($SIG{HUP} // "") ne "IGNORE" } qw(INT TERM HUP);
    $SIG{$_} = sub { $got //= $_[0] } for @caught;

    my $pid = fork() // die "fork: $!\n";
    if (!$pid) {
      setpgrp(0, 0);
      $SIG{$_} = "DEFAULT" for @caught;
      $SIG{$_} = "IGNORE" for qw(TTIN TTOU);
      open(STDIN, "<", "/dev/null") or die "stdin: $!\n";
      { exec { $cmd[0] } @cmd; }
      print STDERR "✋ 起不来 $cmd[0]: $!\n";
      POSIX::_exit(127);
    }
    setpgrp($pid, $pid);

    my $status;
    my $reap = sub { $status = $? if !defined $status && waitpid($pid, WNOHANG) == $pid };

    # 问一条命令,最多等几秒;没答完返回空。反引号和 open "-|" 关句柄、退出时都会等子进程,等于没时限。
    sub ask {
      my ($wait, @query) = @_;
      pipe(my $read, my $write) or return "";
      my $child = fork() // return "";
      if (!$child) {
        close($read);
        open(STDOUT, ">&", $write) or POSIX::_exit(127);
        { exec { $query[0] } @query; }
        POSIX::_exit(127);
      }
      close($write);
      my ($out, $end) = ("", time + $wait);
      while ((my $left = $end - time) > 0) {
        vec(my $ready = "", fileno($read), 1) = 1;
        next unless select($ready, undef, undef, $left) > 0;
        my $n = sysread($read, $out, 65536, length $out);
        next unless defined $n && $n == 0;
        waitpid($child, WNOHANG);
        return $out;
      }
      kill "KILL", $child;
      return "";
    }

    sub descendants {
      my ($root) = @_;
      my %kids;
      for (split /\n/, ask(3, "ps", "-axo", "pid=,ppid=,command=")) {
        my ($p, $pp, $c) = /\A\s*(\d+)\s+(\d+)\s+(.*)/ or next;
        push @{ $kids{$pp} }, $p unless $c =~ /GradleDaemon/;
      }
      my @todo = ($root);
      my @all;
      while (@todo) {
        my @next = @{ $kids{ shift @todo } // [] };
        push @all, @next;
        push @todo, @next;
      }
      return @all;
    }

    my $stop = sub {
      my ($sig) = @_;
      my @tree = descendants($pid);
      kill $sig, -$pid, @tree;
      kill "CONT", -$pid, @tree;
      my $end = time + $grace;
      while (time < $end) {
        $reap->();
        last unless kill(0, -$pid) || grep { kill 0, $_ } @tree;
        sleep 0.1;
      }
      kill "KILL", -$pid, @tree;
      waitpid($pid, 0) unless defined $status;
    };

    # 只试一下锁,试完随句柄放掉。进程一死(僵尸也算)内核就放锁;打不开但文件还在,不算没了。
    sub gone {
      my ($path) = @_;
      open(my $fh, "<", $path) or return $! == POSIX::ENOENT();
      return flock($fh, LOCK_SH | LOCK_NB);
    }

    my $deadline = time + $secs;
    my $looked = 0;
    while (1) {
      $reap->();
      if ($owner && !$got && time - $looked >= 1) {
        $looked = time;
        $got = "TERM" if gone($owner);
      }
      last if defined $status && !$got;
      if ($got) {
        $stop->($got);
        # INT 要让自己也死于信号,外层 sh 才会跟着停;TERM/HUP 直接退出码,免得 sh 把整段脚本打出来。
        if ($got eq "INT") { $SIG{INT} = "DEFAULT"; kill "INT", $$; }
        exit($got eq "INT" ? 130 : $got eq "HUP" ? 129 : 143);
      }
      if (time >= $deadline) {
        print STDERR "⏱  等到上限了(${secs} 秒),停在:$desc\n";
        $stop->("TERM");
        exit 124;
      }
      sleep 0.1;
    }
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
  ' -- "$@"
}

vela_queued() {
  [ "${VELA_SKIP_QUEUE:-0}" = 1 ] || { [ -n "${VELA_QUEUE_TICKET:-}" ] && [ -e "$VELA_QUEUE_TICKET" ]; }
}

vela_worktree_path() {
  vw_real=$(cd "$2" 2>/dev/null && pwd -P) || return 1
  vw_list=$(git -C "$1" worktree list --porcelain | sed -n 's/^worktree //p') || return 1
  vw_main=$(printf '%s\n' "$vw_list" | head -n 1)
  vw_main=$(cd "$vw_main" 2>/dev/null && pwd -P) || return 1
  [ "$vw_real" != "$vw_main" ] || return 1
  printf '%s\n' "$vw_list" | while IFS= read -r vw_item; do
    if [ "$(cd "$vw_item" 2>/dev/null && pwd -P)" = "$vw_real" ]; then
      printf '%s\n' "$vw_real"
      break
    fi
  done | grep .
}

# vela_mktemp <worktree> <名字> [-d]:在该 worktree 的 .build/tmp/ 里建临时文件(带 -d 建目录),输出路径。
# 临时文件一律在 worktree 里(2026-12-30 用户定):用完照旧自己删,被强行终止来不及删的,拆 worktree 时一起没。
vela_mktemp() {
  mkdir -p "$1/.build/tmp" && mktemp ${3:+"$3"} "$1/.build/tmp/$2.XXXXXX"
}
