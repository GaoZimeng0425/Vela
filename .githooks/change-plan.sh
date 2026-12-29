#!/bin/sh
# 按改动路径分流门禁与部署 — 被 feat-done.sh、post-merge 的**已安装副本** source。
# 同 freshness.sh:本文件不被 install.sh 复制,调用方从主检出的源目录读取,
# 所以逻辑永远跟着 develop 走,也不进 freshness 的副本比对清单。
#
# 仓库有两条构建链(ADR-0036 第 5 节):根目录的 SwiftPM(Mac 端)与 android/
# 下的 gradle(Android 端);proto/ 是两端共用的契约,Swift 侧从它生成代码,
# gradle 构建时也从它生成,所以动了 proto/ 两边都要测。
#
# 用法(调用方):
#   . "$main_wt/.githooks/change-plan.sh"
#   plan=$(vela_test_plan "$wt" "$base...HEAD") || exit 1
#   deploy=$(vela_deploy_plan "$primary" HEAD^1 HEAD)

# Android 的令牌文件由 DESIGN.md 生成,检查它的测试(DesignTokensTests)在 Swift 测试里。
# 检查它的测试随 Android 令牌生成一起落地;路径与 DesignTokensKotlinGenerator 的
# relativePath 一致,改一处要改两处。
VELA_ANDROID_TOKENS=android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt

# 读一串改动路径(每行一个),输出要跑的测试:swift / gradle / "swift gradle" / none。
# Swift 侧反着判:只有确定与 Mac 端构建和测试无关的路径不触发,其余一律触发
# (测试金样、资源、Package.resolved、DESIGN.md 都会影响 Swift 测试,漏判就是放行)。
# 触发之后具体跑哪几条,由 feat-test.sh 按调用关系再挑。
#   Android 的 DesignTokens.kt → swift + gradle(写在 android/** 前面)
#   android/**                 → gradle
#   proto/**                   → swift + gradle
#   DESIGN.md(根目录)        → swift(令牌源)
#   docs/** .claude/** .claude-flow/** .githooks/** .kit/** research/** spikes/**
#   .mcp.json CAPABILITIES.md 及各处其余 *.md → 不触发
#   其余一切                   → swift
vela_plan_for_paths() {
  vp_swift=0
  vp_gradle=0
  while IFS= read -r vp_path; do
    case "$vp_path" in
      "") ;;
      "$VELA_ANDROID_TOKENS") vp_swift=1; vp_gradle=1 ;;
      android/*) vp_gradle=1 ;;
      proto/*) vp_swift=1; vp_gradle=1 ;;
      DESIGN.md) vp_swift=1 ;;
      docs/*|.claude/*|.claude-flow/*|.githooks/*|.kit/*|research/*|spikes/*) ;;
      .mcp.json|CAPABILITIES.md|*.md) ;;
      *) vp_swift=1 ;;
    esac
  done
  vp_out=""
  [ "$vp_swift" = 1 ] && vp_out="swift"
  [ "$vp_gradle" = 1 ] && vp_out="${vp_out:+$vp_out }gradle"
  echo "${vp_out:-none}"
}

# 下面两处 git diff 都固定:
#   --no-renames:改名拆成「删旧 + 加新」两条,否则 Sources/x → android/x 只露出新路径;
#   core.quotePath=false:中文等非 ASCII 路径原样输出,不加引号转义(否则 case 匹配不上);
# 都不依赖用户的全局配置。
#
# vela_test_plan <repo> <rev-range>:feat-done 的测试门禁要跑什么。
# git diff 出错返回非 0(调用方中止 = fail-closed),不降级成「没改动」。
vela_test_plan() {
  vt_files=$(git -c core.quotePath=false -C "$1" diff --no-renames --name-only "$2") || return 1
  printf '%s\n' "$vt_files" | vela_plan_for_paths
}

# 读一串改动路径,全部在 android/ 下输出 android-only,否则输出 build。
# 空列表算 build:保持原有行为,只在确定只动了 Android 时才不构建。
vela_deploy_for_paths() {
  vd_seen=0
  vd_other=0
  while IFS= read -r vd_path; do
    case "$vd_path" in
      "") ;;
      android/*) vd_seen=1 ;;
      *) vd_other=1 ;;
    esac
  done
  if [ "$vd_seen" = 1 ] && [ "$vd_other" = 0 ]; then
    echo "android-only"
  else
    echo "build"
  fi
}

# vela_deploy_plan <repo> <from> <to>:post-merge 要不要跑 scripts/build-app.sh。
# git diff 出错时输出 build —— 宁可多构建一次,不静默漏掉部署。
vela_deploy_plan() {
  if vd_files=$(git -c core.quotePath=false -C "$1" diff --no-renames --name-only "$2" "$3"); then
    printf '%s\n' "$vd_files" | vela_deploy_for_paths
  else
    echo "build"
  fi
}
