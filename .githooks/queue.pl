#!/usr/bin/perl
# 全机重活排队:swift build / swift test / gradle / git feat-done 按 CPU 忙闲决定一起跑几个。
# 多个会话同时编译时负载上两百,谁都快不了;所以忙的时候一个一个来,闲的时候才放下一个进来。
#
# 用法:
#   queue.pl                                  现状:在跑的、排队的、最近跑完的 5 条(git queue)
#   queue.pl [--limit 秒] [--grace 秒] [--label 文字] 命令…
#                                             重活排队再跑,不是重活直接执行;带 --limit 一律当重活。
#                                             --grace:到点或被打断后给它收尾的时间,只给这一层
#   queue.pl --claude-env                     会话开始钩子用:把 queue-bin/ 放到该会话 PATH 最前
#   queue-bin/ 里的 swift、timeout、gtimeout  指到 queue-front.sh,可能是重活才转到这里
#
# 什么算重活:swift build、swift test(只问路径、版本、帮助的不算);gradlew(只查排版、列任务、停守护进程的
# 不算);git feat-test、git feat-done。会看穿 timeout、env、nice、rtk、sh 脚本 这几层外壳,看不穿的直接
# 执行 — 里面的 swift 走 PATH 时会自己排队。
#
# 规则:按到达顺序。没有在跑的就直接开跑;有在跑的,排在最前的那个要同时满足下面几条才一起跑:
#   · 在跑的不到 git config vela.queueMax 个(默认 3;设成 1 就是一次一个)
#   · 最近开跑的那个已经跑了 vela.queueWarmup 秒(默认 30,等它的占用显出来)
#   · 不是同一件活(同一个工作树,或对它的 git feat-done):它们抢同一个 .build
#   · 现量 2 秒的 CPU 占用低于 vela.queueCpu(默认 50,百分比);量不出来按忙算
# 只在开跑那一刻看 CPU,跑起来之后不会被停。vela.queueSlots(默认 1)是不看 CPU 就能一起跑的个数。
# 还没轮到就被杀的,600 秒内
# 同一个工作树重来回到原位。已经占着位置的里面再调用,直接执行:认 VELA_QUEUE_TICKET 指向的文件还在;
# 环境被清掉时,认在跑的那张票的主人是自己的上级进程。
# 排队时起它的进程没了(上级变成 1 号),不再开跑,按「没轮到」退出 143;nohup 起的照跑。
# 进来时就忽略的 INT / TERM / HUP 保持忽略。queue.pl 被 kill -9,它起的命令由 vela_limit 整棵收掉。
#
# 时限:排队最多 VELA_QUEUE_LIMIT 秒(默认 3600),到点退出 75。轮到之后最多 --limit /
# VELA_QUEUE_RUN_LIMIT 秒(默认 2700;认得出的 git feat-test 7200、git feat-done 10800),到点 124。
# 外面套的 alarm、timeout 只算跑的时间,不算排队的时间。
#
# 哪些算重活的判断在同目录的 queue-heavy.pl,现状与会话钩子在 queue-tools.pl。
# 谁调用:Claude Code 会话(经 .claude/settings.json 的会话开始钩子改 PATH)、git queue、
# feat-test.sh、feat-done.sh、android/gradlew。不被 install.sh 复制,从主检出读。
# 状态放在 git 公共目录的 vela-queue/:数字名的是票(主人持有它的 flock,进程一死内核就放),
# lock 是发票与扫描用的总锁,log 是流水(开始时间、工作树、命令、等待秒、运行秒、CPU 秒、退出码)。
# 排队本身坏了不挡干活:说一声,直接执行。逃生口 VELA_SKIP_QUEUE=1。
use strict;
use warnings;
use Cwd qw(abs_path);
use Fcntl qw(:flock O_RDWR O_CREAT O_EXCL);
use File::Basename qw(basename dirname);
use POSIX qw(strftime :sys_wait_h);
use Time::HiRes qw(time sleep);

use constant { KEEP_DEAD => 600, LOCK_WAIT => 10 };

# 外面用 alarm+exec 套的时限会带进来:先收下,排队时不计,轮到了当运行时限。
my $alarm_left = alarm(0);
my $start_ppid = getppid();
# 起它的人(nohup 之类)让忽略的信号,不接手。
my %ignored = map { $_ => ($SIG{$_} // "") eq "IGNORE" } qw(INT TERM HUP);
my $script = abs_path(__FILE__);
my $here = dirname($script);
our $queue_dir;
my ($ticket, $ticket_fh, $signal);

# ── 小工具 ──

sub positive { my ($v) = @_; return defined $v && $v =~ /\A[1-9][0-9]*\z/ ? $v : undef }

# 跑一条 git 问话。钩子环境里的 GIT_DIR 会盖掉 -C,问之前拿掉(只影响这次问话)。
sub git_line {
  my (@args) = @_;
  local %ENV = %ENV;
  delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE)};
  my $pid = open(my $out, "-|") // return undef;
  if (!$pid) {
    open(STDERR, ">", "/dev/null");
    { exec "git", @args; }
    POSIX::_exit(127);
  }
  my $line = <$out>;
  close($out) or return undef;
  chomp $line if defined $line;
  return $line;
}

sub common_dir { return git_line("-C", $here, "rev-parse", "--path-format=absolute", "--git-common-dir") }

# gradlew 经 sh 起(不靠可执行位,$0 不带斜杠也找得到),并告诉它这次别再转回来。
sub through_sh {
  my (@cmd) = @_;
  return @cmd unless basename($cmd[0]) eq "gradlew";
  $ENV{VELA_QUEUE_PASS} = 1;
  return ("/bin/sh", @cmd);
}

# 不排队,直接跑,退出码照传。另起子进程再换成目标命令,不能原地 exec(原因见 queue-front.sh 文件头)。
sub run_direct {
  my @cmd = through_sh(@_);
  my $pid = fork() // do { print STDERR "✋ fork: $!\n"; exit 1 };
  if (!$pid) {
    $SIG{$_} = $ignored{$_} ? "IGNORE" : "DEFAULT" for qw(INT TERM HUP);
    alarm($alarm_left) if $alarm_left;
    { exec { $cmd[0] } @cmd; }
    print STDERR "✋ 起不来 $cmd[0]: $!\n";
    POSIX::_exit(127);
  }
  # 在终端前台按 Ctrl-C,子进程自己也收得到,不转发第二次;timeout 会自立进程组,收不到,要转发。
  my $in_front = 0;
  if (basename($cmd[0]) !~ /\Ag?timeout\z/ && open(my $tty, "<", "/dev/tty")) {
    $in_front = (POSIX::tcgetpgrp(fileno $tty) // -1) == getpgrp();
  }
  $SIG{INT} = sub { kill("INT", $pid) unless $in_front } unless $ignored{INT};
  for my $name (grep { !$ignored{$_} } qw(TERM HUP)) {
    $SIG{$name} = sub { kill($name, $pid) };
  }
  waitpid($pid, 0);
  exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
}

# 排队坏了:里面的调用(feat-done 重进自己)也别再来排,否则会原地打转。
sub give_up {
  my ($why, @cmd) = @_;
  print STDERR "⚠️  排队脚本用不了($why),直接执行\n";
  $ENV{VELA_SKIP_QUEUE} = 1;
  unlink $ticket if defined $ticket;
  run_direct(@cmd);
}

# ── 票 ──

# 在总锁下做一件事;总锁只拿几毫秒,10 秒拿不到就是坏了。
sub locked {
  my ($code) = @_;
  open(my $lock, ">>", "$queue_dir/lock") or die "打不开总锁: $!\n";
  my $end = time + LOCK_WAIT;
  until (flock($lock, LOCK_EX | LOCK_NB)) {
    die "${\ LOCK_WAIT} 秒拿不到总锁\n" if time >= $end;
    sleep 0.02;
  }
  my @result = $code->();
  close($lock);
  return wantarray ? @result : $result[0];
}

# 读出所有还算数的票(按号排),顺手删掉过期的。须在总锁下调用。
sub scan {
  opendir(my $dir, $queue_dir) or die "读不了队列目录: $!\n";
  my @found;
  for my $number (sort { $a <=> $b } grep { /\A\d+\z/ } readdir $dir) {
    my $path = "$queue_dir/$number";
    open(my $fh, "+<", $path) or next;
    my %t = (number => $number, path => $path);
    my $line = <$fh> // "";
    chomp $line;
    @t{qw(state tree label since pid)} = split /\t/, $line;
    # 自己的票不能拿来试锁:是另一个打开的文件,会被自己挡住而误判,所以直接算活。
    $t{live} = (defined $ticket && $path eq $ticket) || !flock($fh, LOCK_EX | LOCK_NB);
    if (!$t{live} && (($t{state} // "") ne "wait" || time - (stat $fh)[9] > KEEP_DEAD)) {
      unlink $path;
      next;
    }
    push @found, \%t;
  }
  return @found;
}

# 就地改写:锁挂在这个文件上,不能换文件。须在总锁下调用。
sub write_ticket {
  my ($state, $tree, $label) = @_;
  seek($ticket_fh, 0, 0);
  truncate($ticket_fh, 0);
  print {$ticket_fh} join("\t", $state, $tree, $label, int(time), $$), "\n";
}

sub take_ticket {
  my ($tree, $label) = @_;
  locked(sub {
    my @all = scan();
    my ($old) = grep { !$_->{live} && $_->{tree} eq $tree } @all;
    my $number = $old ? $old->{number} : int(time * 1e6);
    $number = $all[-1]{number} + 1 if !$old && @all && $number <= $all[-1]{number};
    $ticket = sprintf("%s/%.0f", $queue_dir, $number);
    sysopen($ticket_fh, $ticket, O_RDWR | O_CREAT | ($old ? 0 : O_EXCL)) or die "发不了票: $!\n";
    flock($ticket_fh, LOCK_EX | LOCK_NB) or die "锁不住票: $!\n";
    my $unbuffered = select($ticket_fh);
    $| = 1;
    select($unbuffered);
    write_ticket("wait", $tree, $label);
  });
}

# 这张票干的是哪件活:git feat-done 都从主检出跑,认它收尾的那个 worktree,别的认工作树。
sub work_of {
  my ($tree, $label) = @_;
  return $label =~ /\bfeat-done (\S+)/ ? $1 : basename($tree);
}

# 不看 CPU 的那几条都满足,就值得去量一次。
sub may_join {
  my ($rule, $tree, $label, @ahead) = @_;
  return 0 if @ahead >= $rule->{max};
  for my $t (@ahead) {
    return 0 if $t->{state} ne "run" || time - $t->{since} < $rule->{warmup};
    return 0 if work_of($t->{tree}, $t->{label}) eq work_of($tree, $label);
  }
  return 1;
}

# 现量 2 秒的 CPU 占用百分比,量不出来返回 undef。不看 load average:那是排队的长度,滞后几分钟。
# iostat 第一行是开机以来的平均,要最后一行。
sub cpu_busy {
  load_tools();
  my $out = ask(6, "iostat", "-n", "0", "-c", "2", "-w", "2") // return undef;
  my @rows = grep { /\A\s*\d/ } split /\n/, $out;
  return undef if @rows < 2;
  my (undef, undef, $idle) = split " ", $rows[-1];
  return defined $idle && $idle =~ /\A\d+\z/ && $idle <= 100 ? 100 - $idle : undef;
}

# 轮到就把票改成在跑;否则返回挡在前面的票。$idle:刚量过,CPU 是闲的。
# 号比我大但已经在跑的也要算:接回原位的票号可能比正在跑的小。
sub try_start {
  my ($slots, $rule, $idle, $tree, $label) = @_;
  return locked(sub {
    my $mine = basename($ticket);
    my @ahead = grep { $_->{live} && $_->{path} ne $ticket && ($_->{number} < $mine || $_->{state} eq "run") } scan();
    my $go = @ahead < $slots || ($idle && may_join($rule, $tree, $label, @ahead));
    write_ticket("run", $tree, $label) if $go;
    utime undef, undef, $ticket;
    return $go ? () : @ahead;
  });
}

sub describe {
  my ($t, $verb) = @_;
  return sprintf("%s %s(%s %d 秒)", basename($t->{tree}), $t->{label}, $verb, time - $t->{since});
}

sub wait_turn {
  my ($tree, $label, @cmd) = @_;
  my $slots = positive(git_line("-C", $here, "config", "vela.queueSlots")) // 1;
  my %rule = (max => 3, warmup => 30, cpu => 50);
  $rule{$_} = positive(git_line("-C", $here, "config", "vela.queue\u$_")) // $rule{$_} for keys %rule;
  my $limit = positive($ENV{VELA_QUEUE_LIMIT}) // 3600;
  my $start = time;
  my ($said_at, $said_ahead, $busy, $idle);
  # 发票之前认:里层发了票,会顺手接走(撤票时丢掉)同一工作树保住的位置。
  my @running = locked(sub { grep { $_->{live} && $_->{state} eq "run" } scan() });
  if (@running) {
    load_tools();
    my $outer = ancestor_ticket(@running);
    exit(128 + $signal) if $signal;
    if ($outer) {
      $ENV{VELA_QUEUE_TICKET} = $outer->{path};
      run_direct(@cmd);
    }
  }
  take_ticket($tree, $label);
  while (my @ahead = try_start($slots, \%rule, $idle, $tree, $label)) {
    my @running = grep { $_->{state} eq "run" } @ahead;
    my $who = @running ? "正在跑:" . join(";", map { describe($_, "已") } @running) : "前面的还没开跑";
    $who .= sprintf(",CPU %d%%(低于 %d%% 才一起跑)", $busy, $rule{cpu}) if defined $busy;
    if (!defined $said_at) {
      print STDERR "⏳ 排队中:前面 ${\ scalar @ahead} 个,$who。时限由排队脚本管,外面不用再套 timeout",
        "(套了认不出的时限,排队的时间会算进去);停掉重来会回到原来的位置。\n";
    } elsif (@ahead != $said_ahead || time - $said_at >= 60) {
      print STDERR "⏳ 排队中:前面 ${\ scalar @ahead} 个,$who,已等 ${\ int(time - $start)} 秒\n";
    }
    ($said_at, $said_ahead) = (time, scalar @ahead) if !defined $said_at || @ahead != $said_ahead || time - $said_at >= 60;
    if (time - $start >= $limit) {
      print STDERR "⏱  等到上限了($limit 秒),停在:排队,前面还有 ${\ scalar @ahead} 个,$who\n";
      exit 75;
    }
    # 量 CPU 本身要 2 秒,量了就不用再睡。
    $busy = !$signal && may_join(\%rule, $tree, $label, @ahead) ? cpu_busy() : undef;
    $idle = defined $busy && $busy < $rule{cpu};
    sleep 1 unless $signal || $idle;
    # 还没轮到就停:票留在原地(state 仍是 wait),同一工作树重来能接上。
    exit(128 + $signal) if $signal;
    if (!$ignored{HUP} && $start_ppid != 1 && getppid() == 1) {
      print STDERR "起它的进程已经没了,不排了(要留着跑就用 nohup)\n";
      exit 143;
    }
  }
  my $together = $idle ? sprintf(",CPU 占用 %d%%,和在跑的一起跑", $busy) : "";
  print STDERR "▶ 轮到了,等了 ${\ int(time - $start)} 秒$together\n" if defined $said_at;
  return int(time - $start);
}

# ── 跑 ──

sub append_log {
  my (@fields) = @_;
  locked(sub {
    my $log = "$queue_dir/log";
    open(my $out, ">>", $log) or return;
    print {$out} join("\t", @fields), "\n";
    close($out);
    open(my $in, "<", $log) or return;
    my @lines = <$in>;
    return if @lines <= 1000;
    open(my $new, ">", "$log.tmp") or return;
    print {$new} @lines[-500 .. -1];
    close($new) and rename("$log.tmp", $log);
  });
}

# 子进程自成一组:收到的信号发给整组。外层 sh 接住不理、等里面的 vela_limit 收完尾
# (vela_limit 自己装处理函数,它起的命令又恢复默认)。
sub spawn {
  my ($limit, $grace, $desc, @cmd) = @_;
  my $pid = fork() // die "fork: $!\n";
  if (!$pid) {
    setpgrp(0, 0);
    $SIG{$_} = $ignored{$_} ? "IGNORE" : "DEFAULT" for qw(INT TERM HUP);
    $ENV{VELA_QUEUE_TICKET} = $ticket;
    # 两个只给最外层 vela_limit 用一次的变量,它读走就删。
    $ENV{VELA_LIMIT_OWNER} = $ticket;
    delete $ENV{VELA_LIMIT_GRACE_ONCE};
    $ENV{VELA_LIMIT_GRACE_ONCE} = $grace if defined $grace;
    # trap : 而不是忽略:忽略会传给命令,里面就分不出是不是 nohup 起的了。
    { exec "/bin/sh", "-c", 'trap : INT TERM HUP; . "$1/limits.sh" || exit 1; shift; vela_limit "$@"',
        "sh", $here, $limit, $desc, @cmd; }
    POSIX::_exit(127);
  }
  setpgrp($pid, $pid);
  return $pid;
}

# 信号每秒补发一次(vela_limit 可能还没装好处理函数);过了收尾时间很久还收不完就整组杀掉。
sub await_child {
  my ($pid, $grace) = @_;
  my $patience = $grace && $grace + 30 > 60 ? $grace + 30 : 60;
  my ($sent, $first) = (0, 0);
  while (waitpid($pid, WNOHANG) == 0) {
    if ($signal && time - $sent >= 1) {
      $first ||= time;
      kill(time - $first > $patience ? "KILL" : $signal, -$pid);
      $sent = time;
    }
    sleep 0.1;
  }
  return ($? & 127) ? 128 + ($? & 127) : $? >> 8;
}

sub queue_and_run {
  my ($opt, $kind, @cmd) = @_;
  my $label = $opt->{label} // join(" ", basename($cmd[0]), @cmd[1 .. $#cmd]);
  $label =~ s/[\t\r\n]+/ /g;
  $label = substr($label, 0, 80);
  my ($tree, $waited);
  eval {
    die "找不到 limits.sh\n" unless -f "$here/limits.sh";
    my $common = common_dir() or die "问不出 git 公共目录\n";
    $queue_dir = "$common/vela-queue";
    mkdir $queue_dir;
    die "建不了 $queue_dir\n" unless -d $queue_dir && -w _;
    $tree = git_line("rev-parse", "--show-toplevel") // Cwd::getcwd();
    my %number = (HUP => 1, INT => 2, TERM => 15);
    for my $name (grep { !$ignored{$_} } keys %number) {
      $SIG{$name} = sub { $signal //= $number{$name} };
    }
    $waited = wait_turn($tree, $label, @cmd);
    1;
  } or do {
    $SIG{$_} = "DEFAULT" for grep { !$ignored{$_} } qw(INT TERM HUP);
    chomp(my $why = $@);
    give_up($why, @cmd);
  };
  my %default = ("feat-test" => 7200, "feat-done" => 10800);
  my $limit = $opt->{limit} // positive($ENV{VELA_QUEUE_RUN_LIMIT}) // $default{$kind // ""} // 2700;
  $limit = $alarm_left if $alarm_left && $alarm_left < $limit;
  @cmd = through_sh(@cmd);
  my $began = time;
  my $code = await_child(spawn($limit, $opt->{grace}, $label, @cmd), $opt->{grace});
  my $cpu = (times)[2] + (times)[3];
  unlink $ticket;
  eval {
    append_log(strftime("%Y-%m-%d %H:%M:%S", localtime $began), basename($tree), $label,
      $waited, int(time - $began), int($cpu), $code);
  };
  exit $code;
}

# ── 入口 ──

# 旁路子命令在另一个文件里,用到才读。
sub load_tools { require "$here/queue-tools.pl" }

if (@ARGV && $ARGV[0] eq "--claude-env") {
  # 会话开始钩子的 stdout 会进上下文,出错也不能拦会话。
  eval { load_tools(); claude_env() };
  exit 0;
}

my %opt;
while (@ARGV > 1 && $ARGV[0] =~ /\A--(limit|grace|label)\z/) {
  my $name = $1;
  shift @ARGV;
  my $value = shift @ARGV;
  if ($name eq "label") { $opt{label} = $value }
  else { $opt{$name} = positive($value) // do { print STDERR "✋ --$name 要正整数秒\n"; exit 2 } }
}
if (!@ARGV) {
  eval { load_tools(); status(); 1 } or do { print STDERR "✋ 看不了现状: $@"; exit 1 };
  exit 0;
}

my @command = @ARGV;
# 认重活的规则单独一个文件;读不进来按排队坏了处理。
give_up("读不了 queue-heavy.pl", @command) unless eval { require "$here/queue-heavy.pl" };
my $kind = heavy_kind(@command);
my $held = $ENV{VELA_QUEUE_TICKET};
run_direct(@command) if ($ENV{VELA_SKIP_QUEUE} // "") eq "1"
  || (defined $held && $held ne "" && -e $held)
  || (!defined $kind && !defined $opt{limit});
queue_and_run(\%opt, $kind, @command);
