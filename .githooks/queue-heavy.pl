# 哪些命令算重活 — 被 queue.pl require,规则说明见它的文件头。不单独执行。
use strict;
use warnings;
use File::Basename qw(basename);

# 剥掉一层外壳,返回里面的命令;认不出返回空表。
sub unwrap {
  my ($name, @args) = @_;
  if ($name eq "timeout" || $name eq "gtimeout") {
    while (@args && $args[0] =~ /\A-/) {
      my $opt = shift @args;
      last if $opt eq "--";
      if ($opt =~ /\A(?:--kill-after|--signal)\z/) { shift @args }
      elsif ($opt =~ /\A-[fpv]*[ks](.*)\z/) { shift @args if $1 eq "" } # -vk5、-fk 5 这种合写
      elsif ($opt !~ /\A(?:-[fpv]+|--(?:kill-after|signal)=.*|--foreground|--preserve-status|--verbose)\z/) { return }
    }
    shift @args; # 时长
    return @args;
  }
  if ($name eq "env") {
    while (@args && $args[0] =~ /\A-|=/) {
      my $opt = shift @args;
      if ($opt eq "-u") { shift @args }
      elsif ($opt ne "-i" && $opt !~ /\A[A-Za-z_]\w*=/) { return }
    }
    return @args;
  }
  if ($name eq "nice") {
    if (@args && $args[0] eq "-n") { splice @args, 0, 2 }
    elsif (@args && $args[0] =~ /\A-\d+\z/) { shift @args }
    return @args;
  }
  if ($name eq "rtk") {
    shift @args if @args && $args[0] eq "proxy";
    return @args;
  }
  return;
}

sub gradle_is_heavy {
  my (@args) = @_;
  return 0 if grep { /\A--(?:stop|status|version|help)\z/ } @args;
  my @tasks;
  while (@args) {
    my $arg = shift @args;
    if ($arg =~ /\A(?:-p|--project-dir|--console)\z/) { shift @args }
    elsif ($arg !~ /\A-/) { push @tasks, $arg }
  }
  return scalar grep { !/(?:\A|:)(?:spotlessCheck|spotlessApply|tasks|help|projects)\z/ } @tasks;
}

# 返回重活的种类(swift、gradle、feat-test、feat-done),不是重活返回 undef。
sub heavy_kind {
  my (@cmd) = @_;
  return undef unless @cmd;
  my ($name, @args) = (basename($cmd[0]), @cmd[1 .. $#cmd]);
  if ($name eq "swift") {
    return undef unless @args && $args[0] =~ /\A(?:build|test)\z/;
    return undef if grep { /\A(?:--show-bin-path|--version|--help|-h)\z/ } @args;
    return "swift";
  }
  return gradle_is_heavy(@args) ? "gradle" : undef if $name eq "gradlew";
  if ($name eq "git") {
    splice @args, 0, 2 while @args > 1 && $args[0] eq "-C";
    return @args && $args[0] =~ /\A(feat-test|feat-done)\z/ ? $1 : undef;
  }
  if ($name eq "sh" || $name eq "bash") {
    return @args && basename($args[0]) eq "gradlew" ? heavy_kind(@args) : undef;
  }
  return heavy_kind(unwrap($name, @args));
}

1;
