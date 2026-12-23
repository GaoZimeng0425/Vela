#!/bin/sh
# 开工固定步骤:检查工具 → 复用主检出的 SwiftPM 依赖缓存 → swift package resolve。
# feat.sh 建好 worktree 后调用;失败了可单独重跑(幂等):
#   sh .githooks/worktree-setup.sh <worktree 路径>
# 不被 install.sh 复制,从源目录直接执行。
#
# 为什么要克隆:新 worktree 冷装依赖要几分钟以上;cp -c(APFS 写时复制)克隆
# repositories、checkouts、workspace-state.json 只要几秒。checkouts 里的 git 配置
# 写死了主检出 .build 的绝对路径,必须改成自己的,否则这个 worktree 会读写主检出。
# 编译产物不克隆(里面有绝对路径)。.gradle 依赖缓存在 ~/.gradle 全局共用,没有要装的。
set -e

dir=$(cd "$(dirname "$0")" && pwd -P)
if [ ! -f "$dir/limits.sh" ]; then
  echo "✋ 找不到 $dir/limits.sh — .githooks 版本不齐,先把主检出的 develop 更新到最新。" >&2
  exit 1
fi
. "$dir/limits.sh"

if [ -z "${1:-}" ] || ! wt=$(vela_worktree_path "$dir" "$1"); then
  echo "usage: sh .githooks/worktree-setup.sh <worktree 路径>(本仓库的 worktree,不能是主检出)" >&2
  exit 1
fi
main_wt=$(git -C "$dir" worktree list --porcelain | sed -n 's/^worktree //p' | head -n 1)
main_wt=$(cd "$main_wt" && pwd -P)
started=$(date +%s)

# ── 工具检查:swift 必须有;Android 的两样缺了只提示(不是每个功能都动 Android)──
if ! command -v swift >/dev/null 2>&1; then
  echo "✋ 找不到 swift — 装 Xcode 或命令行工具后重跑。" >&2
  exit 1
fi
for tool in swiftlint swiftformat; do
  command -v "$tool" >/dev/null 2>&1 || echo "⚠️  没有 $tool — 收尾时要用,brew install $tool" >&2
done
if [ -f "$wt/android/gradlew" ]; then
  java_home="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"
  android_home="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
  [ -x "$java_home/bin/java" ] || echo "⚠️  没有 JDK 17($java_home)— 动 Android 前先 brew install openjdk@17" >&2
  [ -d "$android_home" ] || echo "⚠️  没有 Android SDK($android_home)— 动 Android 前先装好或设 ANDROID_HOME" >&2
fi

# 把 <目录> 下 git 元数据与 workspace-state.json 里的 <旧路径> 按字面换成 <新路径>,
# 换完再读一遍,有残留就失败。路径走参数,不拼进正则。
rewrite_paths() {
  find "$1" -type f \( -name workspace-state.json -o -name config -o -name alternates -o -name packed-refs \) \
    -exec perl -e '
      use strict;
      use warnings;
      my ($old, $new) = splice(@ARGV, 0, 2);
      my $left = 0;
      sub slurp {
        open(my $in, "<:raw", $_[0]) or die "读不了 $_[0]: $!\n";
        local $/;
        return scalar(<$in>) // "";
      }
      for my $file (@ARGV) {
        my $text = slurp($file);
        next unless index($text, $old) >= 0;
        $text =~ s/\Q$old\E/$new/g;
        chmod((stat $file)[2] | 0200, $file);
        open(my $out, ">:raw", $file) or die "写不了 $file: $!\n";
        print {$out} $text;
        close($out) or die "写不了 $file: $!\n";
        if (index(slurp($file), $old) >= 0) { print STDERR "仍有旧路径: $file\n"; $left = 1; }
      }
      exit $left;
    ' -- "$2" "$3" {} +
}

# 先克隆进暂存目录,改完核对通过才挪到位:半途失败或被打断不会留下指向主检出的缓存。
clone_cache() {
  stage="$wt/.build/.vela-clone.$$"
  mkdir -p "$stage" &&
    cp -cR "$main_wt/.build/repositories" "$main_wt/.build/checkouts" \
      "$main_wt/.build/workspace-state.json" "$stage/" &&
    rewrite_paths "$stage" "$main_wt/.build" "$wt/.build" &&
    mv "$stage/repositories" "$stage/checkouts" "$wt/.build/" &&
    mv "$stage/workspace-state.json" "$wt/.build/" &&
    rmdir "$stage"
}
stage=""
trap '[ -z "$stage" ] || rm -rf "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# 标记:这份缓存是克隆来的、还没 resolve 成功过。重跑时据此决定能否清掉重装。
cloned="$wt/.build/.vela-cloned"
source_note="冷装"
if [ -e "$wt/.build/repositories" ] || [ -e "$wt/.build/checkouts" ] || [ -e "$wt/.build/workspace-state.json" ]; then
  source_note="沿用已有缓存"
elif [ -d "$main_wt/.build/repositories" ] && [ -d "$main_wt/.build/checkouts" ] &&
  [ -f "$main_wt/.build/workspace-state.json" ] &&
  cmp -s "$main_wt/Package.resolved" "$wt/Package.resolved"; then
  echo "📦 克隆主检出的依赖缓存…"
  mkdir -p "$wt/.build" && : >"$cloned"
  if clone_cache; then
    source_note="克隆主检出缓存"
  else
    echo "⚠️  克隆或路径改写失败 — 清掉克隆出来的部分,退回冷装" >&2
    rm -rf "$stage" "$wt/.build/repositories" "$wt/.build/checkouts" "$wt/.build/workspace-state.json" "$cloned"
  fi
  stage=""
fi

before=$(cksum "$wt/Package.resolved" 2>/dev/null || echo none)
echo "📦 swift package resolve…"
resolve() {
  (cd "$wt" && vela_limit "${VELA_RESOLVE_LIMIT:-900}" "swift package resolve" swift package resolve)
}
rc=0
resolve || rc=$?
# 主检出正在编译时可能克隆到半成品:清掉冷装,只重试这一次。超时和被打断不重试。
case "$rc" in
  0 | 124 | 129 | 130 | 143) ;;
  *)
    if [ -f "$cloned" ]; then
      echo "⚠️  用克隆来的缓存装依赖失败 — 清掉,冷装一次" >&2
      rm -rf "$wt/.build/repositories" "$wt/.build/checkouts" "$wt/.build/workspace-state.json" "$cloned"
      source_note="克隆失败后冷装"
      rc=0
      resolve || rc=$?
    fi
    ;;
esac
if [ "$rc" != 0 ]; then
  echo "❌ 依赖没装好。重跑: sh \"$main_wt/.githooks/worktree-setup.sh\" \"$wt\"" >&2
  exit 1
fi
rm -f "$cloned"
if [ "$(cksum "$wt/Package.resolved" 2>/dev/null || echo none)" != "$before" ]; then
  echo "❌ resolve 改动了 Package.resolved — 依赖版本和仓库记录的不一致。" >&2
  echo "   查看: git -C \"$wt\" diff Package.resolved" >&2
  exit 1
fi
echo "✅ 依赖就绪($source_note,用时 $(($(date +%s) - started)) 秒)"
