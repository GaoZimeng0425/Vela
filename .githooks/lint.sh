#!/bin/sh
# lint 与格式门禁(Swift:SwiftLint + SwiftFormat;Kotlin:Spotless + Android Lint)— 被 pre-commit、feat-done.sh source(先 source
# limits.sh)。同 limits.sh:本文件不被 install.sh 复制,从主检出的源目录读取。
# 规则:.swiftlint.yml 只抓可能是真错的;.swiftformat 只管排版。只查不改。
# 分支里没有某个工具的配置文件(比这道门禁早的老分支)就跳过那个工具 —— 绝不能
# 退回默认规则。逃生口:VELA_SKIP_LINT=1(全部一起跳)。
# Kotlin 的规则与工具版本只认 android/ 的 Gradle 工程,不另装 ktlint。

vela_lint_config() {
  case "$1" in swiftlint) echo .swiftlint.yml ;; *) echo .swiftformat ;; esac
}

vela_lint_old_branch() {
  echo "⏭  分支里没有 $(vela_lint_config "$1")(比这道门禁早)— 跳过 $1,先把 develop 合进分支" >&2
}

# vela_lint <根目录> <-z 分隔的文件清单(相对根目录)>:清单为空直接通过。
# 必须在根目录跑且不传 --config,否则嵌套配置(Tests/.swiftlint.yml)失效;
# --force-exclude 让显式点名的文件也遵守 excluded。
vela_lint() {
  [ -s "$2" ] || return 0
  if vl_out=$(vela_limit "${VELA_LINT_LIMIT:-120}" "swiftlint" sh -c \
    'cd "$1" && xargs -0 swiftlint lint --strict --quiet --force-exclude <"$2"' sh "$1" "$2" 2>&1); then
    vl_rc=0
  else
    vl_rc=$?
    # 清单里全是 excluded 的文件(比如只重新生成了 proto)时 swiftlint 报错退出,不算违规。
    if [ -n "$vl_out" ] && ! printf '%s\n' "$vl_out" | grep -qv '^Error: No lintable files found'; then
      return 0
    fi
  fi
  [ -z "$vl_out" ] || printf '%s\n' "$vl_out"
  return "$vl_rc"
}

# vela_format <根目录> <-z 清单>:只检查(--lint)。excluded 的文件点名传入也会跳过。
# 不过时附一条能直接复制的修复命令(路径相对仓库根)。
vela_format() {
  [ -s "$2" ] || return 0
  vf_dir=$(cd "$1" && pwd -P) || return 1
  if vf_out=$(vela_limit "${VELA_LINT_LIMIT:-120}" "swiftformat" sh -c \
    'cd "$1" && xargs -0 swiftformat --lint <"$2"' sh "$vf_dir" "$2" 2>&1); then
    return 0
  else
    vf_rc=$?
  fi
  # 不能用 --quiet(连违规位置一起吞掉),这里只留带行号的行;一条都没有(超时、
  # 工具本身报错)就原样打出来。
  # macOS 的 /var 是 /private/var 的链接,swiftformat 报的是不带 /private 的那种,两种都剥。
  printf '%s\n' "$vf_out" | VELA_PREFIX="${vf_dir#/private}/" perl -ne '
    s/(?:\/private)?\Q$ENV{VELA_PREFIX}\E//g;
    push @all, $_;
    if (/^(.+?\.swift):\d+:\d+: /) { (my $q = $1) =~ s/\x27/\x27\\\x27\x27/g; $files{"\x27$q\x27"} = 1; print }
    END {
      if (%files) { print "\n   修复: swiftformat ", join(" ", sort keys %files), "\n   然后 git add 这些文件\n" }
      else { print @all }
    }'
  return "$vf_rc"
}

# vela_swift_staged <worktree>:查暂存区里的内容而不是工作区里的
# (部分暂存时两者不同):把要提交的 .swift 与配置导出到临时目录再查。
# 代价是多拷一遍本次提交的文件;白名单里都是单文件规则,看不到别的文件不影响结果。
# 在子 shell 里跑,临时目录随子 shell 退出删掉。
vela_swift_staged() (
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  tmp=$(cd "$tmp" && pwd -P)
  git -C "$1" diff --cached --name-only -z -M --diff-filter=AMRC -- '*.swift' >"$tmp/list" || exit 1
  [ -s "$tmp/list" ] || exit 0
  mkdir "$tmp/tree" &&
    git -C "$1" ls-files -z -- ':(glob)**/.swiftlint.yml' .swiftformat >"$tmp/configs" &&
    cat "$tmp/configs" "$tmp/list" | git -C "$1" checkout-index --prefix="$tmp/tree/" -z --stdin || exit 1
  failed=""
  for tool in swiftlint swiftformat; do
    if ! git -C "$1" cat-file -e ":$(vela_lint_config "$tool")" 2>/dev/null; then
      vela_lint_old_branch "$tool"
    elif ! command -v "$tool" >/dev/null 2>&1; then
      echo "⚠️  没装 $tool — 本次提交不查(收尾时会要求装:brew install $tool)" >&2
    elif [ "$tool" = swiftlint ]; then
      rc=0
      vela_lint "$tmp/tree" "$tmp/list" >"$tmp/out" 2>&1 || rc=$?
      # 报告里的临时路径换回仓库内的相对路径
      VELA_PREFIX="$tmp/tree/" perl -pe 's/\Q$ENV{VELA_PREFIX}\E//g' "$tmp/out" >&2
      [ "$rc" = 0 ] || failed="$failed $tool"
    else
      vela_format "$tmp/tree" "$tmp/list" >&2 || failed="$failed $tool"
    fi
  done
  if [ -n "$failed" ]; then
    echo "" >&2
    echo "✋$failed 没过(查的是暂存区内容)— 改完 git add 再提交;应急:VELA_SKIP_LINT=1 git commit …" >&2
    exit 1
  fi
)

# vela_swift_branch <worktree> <base>:分支改过 .swift 就查改过的那些;
# 改过某个工具的配置,那个工具就查全部。该查而没装工具算没过。
vela_swift_branch() (
  list=$(mktemp "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -f "$list"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  failed=0
  for tool in swiftlint swiftformat; do
    config=$(vela_lint_config "$tool")
    changed=$(git -C "$1" diff --no-renames --name-only "$2...HEAD" -- ":(glob)**/$config") || exit 1
    if [ -n "$changed" ]; then
      git -C "$1" ls-files -z -- '*.swift' >"$list" || exit 1
    else
      git -C "$1" diff --name-only -z -M --diff-filter=AMRC "$2...HEAD" -- '*.swift' >"$list" || exit 1
    fi
    [ -s "$list" ] || continue
    if ! git -C "$1" cat-file -e "HEAD:$config" 2>/dev/null; then
      vela_lint_old_branch "$tool"
    elif ! command -v "$tool" >/dev/null 2>&1; then
      echo "✋ 没装 $tool — 先装:brew install $tool" >&2
      failed=1
    else
      echo "🔎 $tool…"
      if [ "$tool" = swiftlint ]; then
        vela_lint "$1" "$list" || failed=1
      else
        vela_format "$1" "$list" || failed=1
      fi
    fi
  done
  exit "$failed"
)

# vela_gradle <android 目录> <秒> <说明> 任务…:没设 JAVA_HOME、ANDROID_HOME 时补默认值。
# 不过时只留「哪里错了」那一段,认不出来就全打出来。
vela_gradle() (
  vg_dir=$1 vg_limit=$2 vg_desc=$3
  shift 3
  JAVA_HOME=$(vela_java_home) ANDROID_HOME=$(vela_android_home)
  export JAVA_HOME ANDROID_HOME
  cd "$vg_dir" || exit 1
  if vg_out=$(vela_limit "$vg_limit" "$vg_desc" sh ./gradlew "$@" --console=plain 2>&1); then
    exit 0
  else
    vg_rc=$?
  fi
  printf '%s\n' "$vg_out" | perl -ne '
    push @all, $_;
    if (/^\* What went wrong:/) { $on = 1; next }
    $on = 0 if /^\* Try:/;
    push @why, $_ if $on;
    END { print @why ? @why : @all }'
  exit "$vg_rc"
)

vela_java_home() { echo "${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"; }
vela_android_home() { echo "${ANDROID_HOME:-$HOME/Library/Android/sdk}"; }

# 缺什么就输出什么,都在则输出空。
vela_android_missing() {
  if [ ! -x "$(vela_java_home)/bin/java" ]; then
    echo "JDK 17(brew install openjdk@17,或设 JAVA_HOME)"
  elif [ ! -d "$(vela_android_home)" ]; then
    echo "Android SDK(装到 ~/Library/Android/sdk,或设 ANDROID_HOME)"
  fi
}

vela_spotless_fix() {
  echo "   修复: (cd android && JAVA_HOME=$(vela_java_home) ANDROID_HOME=$(vela_android_home) ./gradlew spotlessApply)"
}

# vela_kotlin_staged <worktree>:只查排版(热启动约一秒)。同 Swift,查暂存内容:把构建
# 脚本与要提交的 Kotlin 文件导出到临时目录,在那里跑 Spotless,没改的文件不在里面。
vela_kotlin_staged() (
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/vela-lint.XXXXXX") || exit 1
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  git -C "$1" diff --cached --name-only -z -M --diff-filter=AMRC -- 'android/*.kt' 'android/*.kts' >"$tmp/list" || exit 1
  [ -s "$tmp/list" ] || exit 0
  git -C "$1" cat-file -e :android/gradlew 2>/dev/null || exit 0
  missing=$(vela_android_missing)
  if [ -n "$missing" ]; then
    echo "⚠️  缺 $missing — 本次提交不查 Kotlin(收尾时会要求装)" >&2
    exit 0
  fi
  git -C "$1" ls-files -z -- 'android/*.kts' android/gradlew android/gradle android/gradle.properties \
    ':(glob)android/**/.editorconfig' >>"$tmp/list" &&
    git -C "$1" checkout-index -f --prefix="$tmp/tree/" -z --stdin <"$tmp/list" || exit 1 # -f:暂存的 .kts 会在清单里出现两次
  if ! vela_gradle "$tmp/tree/android" "${VELA_KOTLIN_LINT_LIMIT:-300}" "Kotlin 排版检查" spotlessCheck >&2; then
    vela_spotless_fix >&2
    echo "" >&2
    echo "✋ Kotlin 排版没过(查的是暂存区内容)— 改完 git add 再提交;应急:VELA_SKIP_LINT=1 git commit …" >&2
    exit 1
  fi
)

# vela_kotlin_branch <worktree> <base>:分支动过 android/(文档除外)就全量查排版,再跑
# Android Lint(只有 error 级别会不过,警告不拦)。Lint 要编译,编译结果后面的单元测试接着用。
vela_kotlin_branch() (
  changed=$(git -C "$1" diff --no-renames --name-only "$2...HEAD" -- android ':(exclude)android/*.md') || exit 1
  [ -n "$changed" ] || exit 0
  # 分支里没有 Android 工程:该不该中止由后面的测试门禁判断
  [ -f "$1/android/gradlew" ] || exit 0
  missing=$(vela_android_missing)
  if [ -n "$missing" ]; then
    echo "✋ 缺 $missing — Kotlin 没法查" >&2
    exit 1
  fi
  echo "🔎 Kotlin 排版…"
  if ! vela_gradle "$1/android" "${VELA_KOTLIN_LINT_LIMIT:-300}" "Kotlin 排版检查" spotlessCheck; then
    vela_spotless_fix
    exit 1
  fi
  echo "🔎 Android Lint(要编译,首次约三分钟)…"
  vela_gradle "$1/android" "${VELA_ANDROID_LINT_LIMIT:-1200}" "Android Lint" :app:lintDebug
)

vela_lint_skipped() {
  [ "${VELA_SKIP_LINT:-0}" = "1" ] || return 1
  echo "⏭  VELA_SKIP_LINT=1 — 跳过 lint 与格式检查" >&2
}

# 两个入口:vela_lint_staged <worktree> 给 pre-commit,vela_lint_branch <worktree> <base>
# 给 feat-done。两种语言都查完再报,免得改完一边才看到另一边。
vela_lint_staged() {
  vela_lint_skipped && return 0
  vl_failed=0
  vela_swift_staged "$1" || vl_failed=1
  vela_kotlin_staged "$1" || vl_failed=1
  return "$vl_failed"
}

vela_lint_branch() {
  vela_lint_skipped && return 0
  vl_failed=0
  vela_swift_branch "$1" "$2" || vl_failed=1
  vela_kotlin_branch "$1" "$2" || vl_failed=1
  return "$vl_failed"
}
