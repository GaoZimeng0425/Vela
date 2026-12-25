package com.gaozimeng.vela.android.ui

import android.os.Build
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalView

/**
 * 放行卡与停止键上的触感(docs/research/mobile-prd.md 第 6 节「触感」):放行是系统的「确认」,拒绝与没送到是「拒绝」,
 * 按钮就地变成第二道是一下轻的,真的停掉是一下重的。Android 11 才有「确认」「拒绝」这两种,更早的退回相近的。
 * 系统关了触感反馈时系统自己不震。
 */
internal class CardHaptics(private val view: View) {
    fun confirm() {
        val kind = if (hasOutcomes) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.VIRTUAL_KEY
        view.performHapticFeedback(kind)
    }

    fun reject() {
        val kind = if (hasOutcomes) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS
        view.performHapticFeedback(kind)
    }

    fun tick() {
        view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    fun heavy() {
        view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
    }

    private val hasOutcomes = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
}

@Composable
internal fun rememberCardHaptics(): CardHaptics {
    val view = LocalView.current
    return remember(view) { CardHaptics(view) }
}
