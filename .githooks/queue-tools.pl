# queue.pl 的两个旁路子命令:现状(git queue)、会话开始钩子(--claude-env)。被它 require,不单独执行。
use strict;
use warnings;
use File::Basename qw(basename dirname);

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

1;
