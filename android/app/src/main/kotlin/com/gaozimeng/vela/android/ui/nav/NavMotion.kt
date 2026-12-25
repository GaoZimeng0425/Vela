package com.gaozimeng.vela.android.ui.nav

import androidx.compose.animation.core.SpringSpec
import androidx.compose.animation.core.spring

/**
 * 手机上位移与显隐的弹簧(docs/research/mobile-prd.md 第 6 节,曲线取自 Material 3 的 Standard 一套)。
 * 弹簧没有固定时长:动到一半换了去处,从当下的位置、带着当下的速度接着走;系统关了动画时 Compose 直接给终值。
 * 主题里有了全应用共用的那几个名字之后,这里换成用它们。
 */
internal object NavMotion {
    private const val DAMPING = 0.9f

    /** 换页的进度从 0 走到 1,差不到半个像素才算到位(默认的 0.01 在满屏宽上是十来个像素,收尾会跳一下) */
    const val FINE_THRESHOLD = 0.0004f

    /** 面板、整页:慢速位移 */
    val page: SpringSpec<Float> = spring(DAMPING, 300f, FINE_THRESHOLD)

    /** 审批卡、下拉单:默认位移 */
    fun <T> spatial(): SpringSpec<T> = spring(DAMPING, 700f)

    /** 按钮就地变形:快速位移 */
    fun <T> spatialFast(): SpringSpec<T> = spring(DAMPING, 1_400f)

    /** 透明度、颜色 */
    fun <T> effects(): SpringSpec<T> = spring(1f, 1_600f)
}
