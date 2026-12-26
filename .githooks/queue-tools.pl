# queue.pl 的旁路部分:现状(git queue)、会话开始钩子(--claude-env)、认上级进程。被它 require,不单独执行。
use strict;
use warnings;
use File::Basename qw(basename dirname);
use POSIX qw(:sys_wait_h);
use Time::HiRes qw(time);

our $queue_dir;

sub status {
  my $common = common_dir() or die "问不出 git 公共目录\n";
  $queue_dir = "$common/vela-queue";
  my @all = -d $queue_dir ? locked(\&scan) : ();
  my @running = grep { $_->{live} && $_->{state} eq "run" } @all;
  print "正在跑:\n", @running ? map({ "  " . describe($_, "已跑") . "\n" } @running) : "  (没有)\n";
  my @waiting = grep { $_->{state} eq "wait" } @all;
  print "排队:\n";
  print "  (没有)\n" unless @waiting;
  my $place = 0;
  for my $t (@waiting) {
    print "  ", ++$place, ". ", describe($t, $t->{live} ? "已等" : "中断了,位置还留着;距它上次排上"), "\n";
  }
  print "最近跑完:\n";
  my @log;
  if (open(my $in, "<", "$queue_dir/log")) { @log = <$in> }
  splice @log, 0, @log - 5 if @log > 5;
  for (@log) {
    chomp;
    my ($at, $tree, $label, $waited, $ran, $cpu, $code) = split /\t/;
    print "  $at $tree $label — 等 $waited 秒,跑 $ran 秒,CPU $cpu 秒,退出 $code\n";
  }
}

sub claude_env {
  my $file = $ENV{CLAUDE_ENV_FILE} or return;
  my $common = common_dir() or return;
  my $dir = dirname($common) . "/.githooks/queue-bin";
  (my $quoted = $dir) =~ s/'/'\\''/g;
  my $line = "case \":\$PATH:\" in *:'$quoted':*) ;; *) PATH='$quoted':\$PATH; export PATH ;; esac\n";
  if (open(my $in, "<", $file)) {
    return if grep { $_ eq $line } <$in>;
  }
  open(my $out, ">>", $file) or return;
  print {$out} $line;
}

# 问一条命令,最多等几秒;没答完返回 undef。反引号和 open "-|" 关句柄、退出时都会等子进程,等于没时限。
sub ask {
  my ($wait, @query) = @_;
  pipe(my $read, my $write) or return undef;
  my $child = fork() // return undef;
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
    my $n = sysread($read, $out, 4096, length $out);
    next unless defined $n && $n == 0;
    waitpid($child, WNOHANG);
    return $out;
  }
  kill "KILL", $child;
  return undef;
}

# 在跑的票里,主人是自己上级进程的那张。占着位置的任务清掉环境再调进来时靠它认,否则自己等自己。
# 一层层只问自己的上级(全表扫描会被别的卡死进程连累),问不出就当不是。
sub ancestor_ticket {
  my (@running) = @_;
  my %owner = map { ($_->{pid} // 0) => $_ } @running;
  my $pid = getppid();
  for (1 .. 30) {
    return undef if $pid <= 1;
    return $owner{$pid} if $owner{$pid};
    ($pid) = (ask(3, "ps", "-o", "ppid=", "-p", $pid) // "") =~ /(\d+)/ or return undef;
  }
  return undef;
}

1;
