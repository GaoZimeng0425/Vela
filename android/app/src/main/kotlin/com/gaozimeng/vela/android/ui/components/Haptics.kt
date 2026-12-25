package com.gaozimeng.vela.android.ui.components

import android.os.Build
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalView

/**
 * 触感(docs/research/mobile-prd.md 第 6 节):全应用只有这四种,都走系统的触感反馈——
 * 用户在系统里关了触感就不震。Android 11 起有专门的「确认」「拒绝」,更早的退回手感相近的。
 */
class Haptics(private val view: View) {
    /** 做成了一件要紧的事:放行 */
    fun confirm() = perform(if (hasOutcomes) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.CONTEXT_CLICK)

    /** 没成,或拒绝:没答上、点了拒绝 */
    fun reject() = perform(if (hasOutcomes) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS)

    /** 一下轻的:开始听、停止听、发出、面板到位、要点两下的键点了第一下 */
    fun tick() = perform(HapticFeedbackConstants.CONTEXT_CLICK)

    /** 一下重的:停下这一轮、停下任务、重新开始对话 */
    fun heavy() = perform(HapticFeedbackConstants.LONG_PRESS)

    private val hasOutcomes = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    private fun perform(constant: Int) {
        view.performHapticFeedback(constant)
    }
}

/** 这一页的触感;界面代码里从这里取 */
@Composable
fun rememberHaptics(): Haptics {
    val view = LocalView.current
    return remember(view) { Haptics(view) }
}
