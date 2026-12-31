#!/bin/sh
# git feat-done <name> — merge feature/<name> back into develop (--no-ff) and
# tear down its worktree. Run it from anywhere in the repo (只许从主检出跑).
#
# 流程:worktree 有未提交改动就中止 → 排全机的重活队(queue.pl,占住到结束)
# → 测试门禁(不占锁,几个收尾可以同时测;worktree 内按改动路径跑牵连到的 Swift 测试
# 和/或 gradle 单元测试,不过或超时就中止;分支没有 worktree 也中止,不静默放行)
# → 等合并锁(动主检出的一次只许一个)→ 自动 stash/恢复主检出的未提交改动 →
# checkout develop → merge(触发 post-merge 自动构建)→ stash pop → 清理依赖与产物
# → 拆 worktree(拆不掉就降级为提示,不让收尾失败砸掉已完成的合并)→ 推送 develop。
#
# 测试之前先过 lint 与格式检查,Swift 与 Kotlin 都查(见 lint.sh)。
# 逃生口:VELA_SKIP_LINT=1、VELA_SKIP_TESTS=1、VELA_ALLOW_DIRTY=1、VELA_SKIP_PUSH=1;
# 反过来,VELA_FULL_TESTS=1 让 Swift 测试全部跑。
set -e

name="$1"
if [ -z "$name" ]; then
  echo "usage: git feat-done <name>" >&2
  exit 1
fi

branch="feature/$name"
main_wt=$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')

# 已安装副本过期自检(见 .githooks/freshness.sh):不一致则自动重装,换成新副本接着跑
if [ -f "$main_wt/.githooks/freshness.sh" ]; then
  . "$main_wt/.githooks/freshness.sh"
  vela_check_fresh "$main_wt" rerun "$@" || exit 1
fi

# 只许从主检出跑:worktree 内跑会让 stash 舞步走错地方(stash 记到 feature 分支、
# checkout develop 报 'already used'、pop 把 develop 版内容灌回 worktree)。
here=$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)
if [ "$here" != "$main_wt" ]; then
  echo "✋ feat-done 只在主检出跑(当前在 $here)。" >&2
  echo "   cd \"$main_wt\" && git feat-done $name" >&2
  exit 1
fi

if ! git -C "$main_wt" show-ref --verify --quiet "refs/heads/$branch"; then
  echo "✋ 找不到分支 $branch。" >&2
  exit 1
fi

if [ ! -f "$main_wt/.githooks/limits.sh" ]; then
  echo "✋ 找不到 $main_wt/.githooks/limits.sh — 主检出的 .githooks 比已安装的钩子旧,中止。" >&2
  echo "   去掉 VELA_SKIP_FRESHNESS 重跑 git feat-done $name" >&2
  exit 1
fi
. "$main_wt/.githooks/limits.sh"

# Locate the worktree checked out on this branch (if any).
wt=$(git worktree list --porcelain | awk -v b="refs/heads/$branch" '
  /^worktree /{p=$2} /^branch /{ if ($2==b) print p }')

# ── 未提交 / 未跟踪的改动不会进合并,测试之前就拦下 ──
if [ -n "$wt" ]; then
  if ! dirty=$(git -C "$wt" status --porcelain --untracked-files=normal); then
    echo "✋ 读不出 worktree 状态 — 中止。" >&2
    exit 1
  fi
  if [ -n "$dirty" ]; then
    if [ "${VELA_ALLOW_DIRTY:-0}" = "1" ]; then
      echo "⚠️  worktree 有未提交改动 — 门禁测的是「已提交+未提交」混合态,合并只带走已提交部分" >&2
    else
      echo "✋ worktree 有未提交或未跟踪的改动,合并会漏掉它们 — 中止。" >&2
      printf '%s\n' "$dirty" >&2
      echo "   提交或清掉后重试;明知要漏掉:VELA_ALLOW_DIRTY=1 git feat-done $name" >&2
      exit 1
    fi
  fi
fi

# ── 全机排队:整个收尾(lint → 测试 → 合并 → 构建部署)只排一次,占住位置到结束 ──
# 轮到后整个脚本重进,上面的检查再做一遍(等的时候情况可能变了)。
# 例外:干跑且改动只有文档与开发配置时没有重活。
needs_queue() {
  if vela_queued || [ ! -f "$main_wt/.githooks/queue.pl" ]; then return 1; fi
  [ "${VELA_HOOK_DEBUG:-0}" = 1 ] && [ -n "$wt" ] && [ -f "$main_wt/.githooks/change-plan.sh" ] || return 0
  . "$main_wt/.githooks/change-plan.sh"
  nq_base=$(git -C "$main_wt" merge-base develop "$branch") || return 0
  [ "$(vela_test_plan "$wt" "$nq_base...HEAD")" != none ]
}
if needs_queue; then
  exec perl "$main_wt/.githooks/queue.pl" --limit 10800 --grace 30 --label "git feat-done $name" sh "$0" "$name"
fi

# ── 合并锁:只包住动主检出的那一段(stash / checkout / merge / 部署 / 推送)──
# lint 与测试在各自的 worktree 里跑,不占锁,几个收尾可以同时测。
# 锁是对共享 git 目录里一个文件的 flock,挂在本进程的 fd 9 上:原子、进程一死内核
# 就放,没有「接管死锁」这一步,也就没有竞态。文件内容只是给人看的持有者 pid,不删。
common=$(git -C "$main_wt" rev-parse --git-common-dir)
case "$common" in /*) ;; *) common="$main_wt/$common" ;; esac
lock="$common/vela-feat-done.lock"
locked=0

# 拿不到就等,最多 VELA_MERGE_WAIT 秒(默认 2400,盖得住一次部署的 1800),到点返回 75。
lock_merge() {
  exec 9>>"$lock"
  perl -e '
    use strict; use warnings; use Fcntl ":flock"; use Time::HiRes qw(time sleep);
    my ($path, $limit) = @ARGV;
    $limit = 2400 unless $limit =~ /\A[1-9][0-9]*\z/;
    open(my $f, ">&=", 9) or die "fd 9: $!\n";
    my ($start, $said) = (time, 0);
    until (flock($f, LOCK_EX | LOCK_NB)) {
      my $waited = int(time - $start);
      if (time - $start >= $limit) {
        print STDERR "⏱  等到上限了($limit 秒),停在:等另一个收尾合并完。查是谁占着: lsof \"$path\"\n";
        exit 75;
      }
      if (!$said || time - $said >= 60) {
        $said = time;
        my $pid = "";
        if (open(my $in, "<", $path)) { $pid = <$in> // ""; chomp $pid }
        print STDERR "⏳ 另一个收尾正在合并(pid ", $pid || "未知", "),等它完,已等 $waited 秒\n";
      }
      sleep 0.5;
    }
  ' -- "$lock" "${VELA_MERGE_WAIT:-2400}" || return $?
  locked=1
  echo "$$" >"$lock"
}

unlock_merge() {
  [ "$locked" = 1 ] || return 0
  locked=0
  # 显式解锁,不能只关句柄:git 起的后台进程可能继承了 fd 9,它不退锁就不放。
  perl -e 'use Fcntl ":flock"; open(my $f, ">&=", 9) or die "fd 9: $!\n"; flock($f, LOCK_UN)'
  exec 9>&-
}

# ── 主检出的 stash:栈与别的会话共享,按自己的唯一标记认条目,绝不裸 pop ──
stash_mark=""

stash_hint() {
  echo "    你的改动完整保留在 stash $1 里。" >&2
  echo "    处理完后手动恢复:git -C \"$main_wt\" stash apply $1" >&2
  echo "    查看:git -C \"$main_wt\" stash show -p $1;恢复后在 git stash list 里找到它再 drop。" >&2
}

# 正常路径与退出处理都走这里;先清标记,最多恢复一次。
restore_stash() {
  [ -n "$stash_mark" ] || return 0
  rs_mark=$stash_mark
  stash_mark=""
  rs_sha=$(git -C "$main_wt" stash list --format='%H %gs' | grep -F -- "$rs_mark" | awk '{print $1; exit}')
  [ -n "$rs_sha" ] || return 0
  echo "📦 恢复主检出 stash..."
  # 合并停在一半、或工作区已有别的改动:不往上叠。后者也保证下面的 reset --hard
  # 只会丢掉刚 apply 出来的内容。
  if [ -f "$(git -C "$main_wt" rev-parse --absolute-git-dir)/MERGE_HEAD" ] ||
    [ -n "$(git -C "$main_wt" ls-files -u)" ] ||
    ! git -C "$main_wt" diff --quiet || ! git -C "$main_wt" diff --cached --quiet; then
    echo "⚠️  主检出停在合并一半或还有别的改动 — 没有自动恢复。" >&2
    stash_hint "$rs_sha"
    return 0
  fi
  if git -C "$main_wt" stash apply -q "$rs_sha"; then
    rs_ref=$(git -C "$main_wt" stash list --format='%H %gd' | awk -v h="$rs_sha" '$1==h{print $2; exit}')
    [ -z "$rs_ref" ] || git -C "$main_wt" stash drop -q "$rs_ref"
  else
    # 冲突时工作区是半应用状态,比冲突本身更迷惑:退回干净树,条目还在。
    git -C "$main_wt" reset --hard HEAD -q
    echo "" >&2
    echo "⚠️  恢复冲突,已还原为干净工作区。" >&2
    stash_hint "$rs_sha"
  fi
}

# 构建中按 Ctrl-C:合并提交已经落下,git 却没来得及删 MERGE_HEAD。它是本次的分支、
# 又已在 HEAD 历史里,就只是残留,清掉(不动工作区);不清的话改动不会恢复,下次合并也被拒。
clear_merge_leftover() {
  cm_head=$(git -C "$main_wt" rev-parse -q --verify MERGE_HEAD) || return 0
  [ "$cm_head" = "$(git -C "$main_wt" rev-parse -q --verify "refs/heads/$branch")" ] || return 0
  git -C "$main_wt" merge-base --is-ancestor "$cm_head" HEAD || return 0
  git -C "$main_wt" merge --quit
  echo "⚠️  合并已完成,但构建被打断、收尾没做完。重跑 git feat-done $name 只会补清理和推送,不会重新构建;" >&2
  echo "    要部署另跑: (cd \"$main_wt\" && ./scripts/build-app.sh)" >&2
}

# 合并没成、又不是冲突(多半是钩子拒绝):撤回。分支原样还在,主检出回到合并前;
# 留着半截的话,下一次收尾会把它当成未提交改动。冲突留给人解,不撤。
undo_refused_merge() {
  um_head=$(git -C "$main_wt" rev-parse -q --verify MERGE_HEAD) || return 0
  [ "$um_head" = "$tested" ] || return 0
  [ -z "$(git -C "$main_wt" ls-files -u)" ] || return 0
  if git -C "$main_wt" merge --abort; then
    echo "↩️  合并没成,已撤回,主检出回到合并前" >&2
  else
    echo "⚠️  合并没成,也撤不回 — 主检出停在合并一半,看: git -C \"$main_wt\" status" >&2
  fi
}

on_exit() {
  set +e # 终端断开时 echo 会失败,不能因此跳过恢复和放锁
  trap '' INT TERM HUP
  # 没拿到锁就没动过主检出,别去碰别的收尾留在那里的东西。
  if [ "$locked" = 1 ]; then
    clear_merge_leftover
    restore_stash
    unlock_merge
  fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# 测的是哪个提交:等锁期间分支又动了,就不能拿旧的测试结果去合并。
tested=$(git -C "$main_wt" rev-parse "refs/heads/$branch")

# ── lint 门禁:排在测试前面;Swift 几秒,动了 android/ 要编译一次(逃生口 VELA_SKIP_LINT,不随 VELA_SKIP_TESTS)──
if [ -n "$wt" ]; then
  if [ ! -f "$main_wt/.githooks/lint.sh" ]; then
    echo "✋ 找不到 $main_wt/.githooks/lint.sh — 主检出的 .githooks 比已安装的钩子旧,中止。" >&2
    exit 1
  fi
  . "$main_wt/.githooks/lint.sh"
  if ! lint_base=$(git -C "$main_wt" merge-base develop "$branch") ||
    ! vela_lint_branch "$wt" "$lint_base" 9>&-; then
    echo "❌ lint / 格式检查未过 — 中止合并,worktree 与分支原样保留。应急跳过:VELA_SKIP_LINT=1 git feat-done $name" >&2
    exit 1
  fi
fi

# ── 测试门禁:merge 前在 feature worktree 里跑单元测试 ──
# 合并=自动部署到 /Applications,测试必须在部署之前。按分支相对 develop 改动的
# 路径分流(规则见 change-plan.sh 文件头,ADR-0036 第 5 节),粗看:
#   只动了文档与开发配置 → 跳过门禁
#   android/ → android/ 下 ./gradlew :app:testDebugUnitTest
#   proto/、Android 的 DesignTokens.kt → Swift 测试 + gradle
#   其余一切 → Swift 测试
# Swift 测试只跑改动牵连到的那些(feat-test.sh;找不准时它自己改成全部跑)。
# 分支里没有 android/gradlew:develop 上已有就中止(分支落后,先合 develop),
# 两边都没有(Android 工程还没合进来)才跳过 gradle 并说明。这项与 JAVA_HOME 检查
# 在跑 Swift 测试之前做,不用先跑完 swift 才发现 gradle 跑不了。
# 两项都要跑时先 swift 后 gradle,任一失败即中止。分支没有 worktree 时没有地方
# 跑测试 → 中止(fail-closed),应急走 VELA_SKIP_TESTS(两项都跳过)。
if [ "${VELA_SKIP_TESTS:-0}" = "1" ]; then
  echo "⏭  VELA_SKIP_TESTS=1 — 跳过测试门禁" >&2
elif [ -n "$wt" ]; then
  if [ ! -f "$main_wt/.githooks/change-plan.sh" ]; then
    echo "✋ 找不到 $main_wt/.githooks/change-plan.sh — 主检出的 .githooks 比已安装的钩子旧,中止。" >&2
    echo "   去掉 VELA_SKIP_FRESHNESS 重跑 git feat-done $name(自检会把钩子换回与主检出一致的版本)" >&2
    exit 1
  fi
  . "$main_wt/.githooks/change-plan.sh"
  base=$(git -C "$main_wt" merge-base develop "$branch")
  # 判断出错(git diff 失败)就中止,不降级成「无改动」的 fail-open。
  if ! plan=$(vela_test_plan "$wt" "$base...HEAD"); then
    echo "✋ 读不出本 feature 的改动路径 — 中止。" >&2
    exit 1
  fi
  if [ "$plan" = "none" ]; then
    echo "📄 本 feature 只动了文档与开发配置 — 跳过测试门禁" >&2
  fi
  # gradle 的前置检查不用跑测试就能判断,放在 Swift 测试之前:免得先跑一阵 swift 再中止。
  run_gradle=0
  case " $plan " in
    *" gradle "*)
      if [ -f "$wt/android/gradlew" ]; then
        # 已设的不覆盖;只在子 shell 里导出,不污染后续的合并与 post-merge。
        gate_java_home="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"
        gate_android_home="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
        if [ ! -x "$gate_java_home/bin/java" ]; then
          echo "✋ 环境不对:JAVA_HOME 下没有可执行的 bin/java($gate_java_home)— gradle 测试没法跑,中止。" >&2
          echo "   装 JDK 17(brew install openjdk@17)或把 JAVA_HOME 指到现有的 JDK,再重试 git feat-done $name" >&2
          exit 1
        fi
        run_gradle=1
      elif [ -f "$main_wt/android/gradlew" ]; then
        echo "✋ 本 feature 动了 Android 相关的路径,develop 上已有 android/gradlew,分支里却没有 — 分支落后,中止。" >&2
        echo "   先把 develop 合进分支: cd \"$wt\" && git merge develop,再重试 git feat-done $name" >&2
        exit 1
      else
        echo "📄 本 feature 动了 Android 相关的路径,但 develop 与分支都还没有 android/gradlew(Android 工程未合进来)— 跳过 gradle 测试" >&2
      fi
      ;;
  esac
  case " $plan " in
    *" swift "*)
      if [ ! -f "$main_wt/.githooks/feat-test.sh" ]; then
        echo "✋ 找不到 $main_wt/.githooks/feat-test.sh — 主检出的 .githooks 比已安装的钩子旧,中止。" >&2
        exit 1
      fi
      echo "🧪 测试门禁:在 worktree 跑改动牵连到的 Swift 测试…"
      if ! sh "$main_wt/.githooks/feat-test.sh" --worktree "$wt" --base "$base" 9>&-; then
        echo "" >&2
        echo "❌ Swift 测试未过 — 中止合并,worktree 与分支原样保留。" >&2
        echo "   在 worktree 里 git feat-test 能单独重跑;修复后重试 git feat-done $name;应急跳过:VELA_SKIP_TESTS=1 git feat-done $name" >&2
        exit 1
      fi
      ;;
  esac
  if [ "$run_gradle" = 1 ]; then
    echo "🧪 测试门禁:在 worktree 的 android/ 跑 ./gradlew :app:testDebugUnitTest…"
    if ! (cd "$wt/android" \
          && JAVA_HOME="$gate_java_home" \
          && ANDROID_HOME="$gate_android_home" \
          && export JAVA_HOME ANDROID_HOME \
          && vela_limit "${VELA_GRADLE_LIMIT:-1800}" "gradle 单元测试" \
            sh ./gradlew :app:testDebugUnitTest --console=plain 9>&-); then
      echo "" >&2
      echo "❌ gradle 测试未过 — 中止合并,worktree 与分支原样保留。" >&2
      echo "   修复后重试 git feat-done $name;应急跳过:VELA_SKIP_TESTS=1 git feat-done $name" >&2
      exit 1
    fi
  fi
else
  echo "✋ 分支没有 worktree — 测试门禁没地方跑,中止。" >&2
  echo "   正常流程: git feat <name> 在 worktree 里开发;应急: VELA_SKIP_TESTS=1 git feat-done $name" >&2
  exit 1
fi

# ── 从这里起动主检出:一次只许一个 ──
lock_merge || exit $?
if [ "$(git -C "$main_wt" rev-parse -q --verify "refs/heads/$branch")" != "$tested" ]; then
  echo "✋ 分支 $branch 测完之后又变了(有新提交,或已被别的收尾合并)— 不合并没测过的内容,中止。" >&2
  echo "   分支还在就重跑: git feat-done $name" >&2
  exit 1
fi

# 主检出停在别人没做完的合并上(多半是在解冲突):不能当未提交改动收走,收了合并状态就没了。
# 上次收尾被 kill -9 留下的残留先清掉,那种合并其实已经完成。
clear_merge_leftover
if git -C "$main_wt" rev-parse -q --verify MERGE_HEAD >/dev/null; then
  echo "✋ 主检出停在一次没做完的合并上 — 中止,什么都没动。" >&2
  echo "   解完冲突: cd \"$main_wt\" && git add … && git commit;不要了: git -C \"$main_wt\" merge --abort" >&2
  echo "   然后重跑 git feat-done $name" >&2
  exit 1
fi

# ── 自动 stash 舞步:主检出脏了不挡路,合并完原样恢复 ──
if ! git -C "$main_wt" diff --quiet 2>/dev/null || ! git -C "$main_wt" diff --cached --quiet 2>/dev/null; then
  echo "📦 主检出有未提交改动 — 自动 stash,合并后恢复"
  # 标记先记下再 push:push 途中来信号,退出处理也认得出这一条。
  stash_mark="feat-done auto-stash ($branch) $$-$(date +%s)"
  git -C "$main_wt" stash push -m "$stash_mark"
fi

merge_ok=0
# 9>&-:构建起的常驻进程不该继承锁。
if git -C "$main_wt" checkout develop && git -C "$main_wt" merge --no-ff "$branch" -m "Merge $branch into develop" 9>&-; then
  merge_ok=1
  echo "✅ merged $branch → develop (--no-ff)"
fi

[ "$merge_ok" = 1 ] || undo_refused_merge

# stash 恢复无条件尝试 —— merge/构建失败也不能吞掉用户的暂存改动。
restore_stash

if [ "$merge_ok" != 1 ]; then
  echo "❌ merge 失败(见上)— worktree 与分支保留,修复后重试 git feat-done $name" >&2
  exit 1
fi

# ── 清理并拆 worktree:拆不掉(通常是未提交残留)就降级为提示,不让收尾失败砸掉已完成的合并 ──
if [ -n "$wt" ]; then
  # 有残留就什么都不删,原样留给人看。
  if residue=$(git -C "$wt" status --porcelain --untracked-files=normal) && [ -z "$residue" ]; then
    if [ ! -f "$main_wt/.githooks/worktree-teardown.sh" ]; then
      echo "⚠️  找不到 $main_wt/.githooks/worktree-teardown.sh — 残留进程与构建产物没清理" >&2
    elif ! sh "$main_wt/.githooks/worktree-teardown.sh" "$wt"; then
      echo "⚠️  清理没做完(见上)— 继续拆 worktree" >&2
    fi
  fi
  if git worktree remove "$wt" 2>/dev/null; then
    git -C "$main_wt" branch -d "$branch" || echo "⚠️  分支 $branch 没删掉,手动处理" >&2
    # The last feature leaves an empty .worktree/ behind; don't let it linger.
    rmdir "$main_wt/.worktree" 2>/dev/null || true
    echo "🧹 worktree 已移除"
  else
    echo "" >&2
    echo "⚠️  worktree 拆不掉(通常是有未提交残留)— 合并已完成,残留原样保留:" >&2
    echo "    查看: cd \"$wt\"(要抢救先抢救)" >&2
    echo "    清理: git worktree remove --force \"$wt\" && git branch -D $branch" >&2
  fi
fi

# ── 推送 develop(做完推送是既定规则)。任何一步不成只提示,合并已经完成 ──
push_develop() {
  git -C "$main_wt" remote get-url origin >/dev/null 2>&1 || return 0
  manual="git -C \"$main_wt\" push origin develop"
  if [ "${VELA_SKIP_PUSH:-0}" = "1" ]; then
    echo "⏭  VELA_SKIP_PUSH=1 — 没推送。手动: $manual"
    return 0
  fi
  if ! vela_limit "${VELA_FETCH_LIMIT:-60}" "git fetch origin develop" \
    git -C "$main_wt" fetch origin develop --quiet; then
    echo "⚠️  拉不到 origin/develop — 没推送。稍后手动: $manual" >&2
    return 0
  fi
  if ! ahead=$(git -C "$main_wt" rev-list --count origin/develop..develop) ||
    ! behind=$(git -C "$main_wt" rev-list --count develop..origin/develop); then
    echo "⚠️  数不出与 origin/develop 的差距 — 没推送。手动: $manual" >&2
    return 0
  fi
  echo "⬆️  develop 领先 origin/develop $ahead 个提交,落后 $behind 个"
  git -C "$main_wt" --no-pager log --oneline origin/develop..develop
  if [ "$behind" -gt 0 ]; then
    echo "⚠️  远端有本地没有的提交 — 没推送。先同步 develop,再: $manual" >&2
    return 0
  fi
  [ "$ahead" -gt 0 ] || return 0
  if vela_limit "${VELA_PUSH_LIMIT:-120}" "git push origin develop" \
    git -C "$main_wt" push origin develop; then
    echo "✅ 已推送 origin/develop($ahead 个提交)"
  else
    echo "⚠️  推送没成(合并不受影响)。手动: $manual" >&2
  fi
}
push_develop
