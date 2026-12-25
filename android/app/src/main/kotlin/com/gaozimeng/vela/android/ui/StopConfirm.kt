package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlinx.coroutines.delay

/** 停掉一件任务要点两下:第一下按钮就地变成这几个字 */
internal const val STOP_FOR_REAL = "真的停掉"

/**
 * 就地两下才算数的动作(停下任务、重新开始对话):第一下 [armed],按钮换成第二道的样子;
 * [ARMED_MS] 里没再点就变回去。刚变的那一小会儿([SETTLE_MS])不算数:手抖连点两下不会直接做掉。
 */
@Stable
internal class TwoStep {
    var armed by mutableStateOf(false)
        internal set

    internal var ready = false

    /** 点了一下;返回真 = 这一下是第二下,该做了 */
    fun press(): Boolean {
        if (!armed) {
            ready = false
            armed = true
            return false
        }
        if (!ready) return false
        armed = false
        return true
    }
}

@Composable
internal fun rememberTwoStep(): TwoStep {
    val step = remember { TwoStep() }
    LaunchedEffect(step.armed) {
        step.ready = false
        if (!step.armed) return@LaunchedEffect
        delay(SETTLE_MS)
        step.ready = true
        delay(ARMED_MS - SETTLE_MS)
        step.armed = false
    }
    return step
}

/** 第一道:平时的样子 [idle];第二道:一粒红底的「真的停掉」。[enabled] 为假(停止发出去了、在等回应)时点不了 */
@Composable
internal fun StopTwice(
    step: TwoStep,
    enabled: Boolean,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
    icon: ImageVector? = null,
    idle: @Composable (onPress: () -> Unit) -> Unit,
) {
    val haptics = rememberHaptics()
    val press = {
        if (step.press()) {
            haptics.heavy()
            onStop()
        } else {
            haptics.tick()
        }
    }
    AnimatedContent(
        targetState = step.armed,
        modifier = modifier,
        contentAlignment = Alignment.CenterEnd,
        transitionSpec = {
            fadeIn(velaEffects()) togetherWith fadeOut(velaEffects()) using
                SizeTransform(clip = false) { _, _ -> velaSpatialFast() }
        },
        label = "stopTwice",
    ) { armed ->
        if (armed) {
            CapsuleButton(
                text = STOP_FOR_REAL,
                onClick = press,
                background = VelaColors.redTint,
                tint = VelaColors.red,
                enabled = enabled,
                icon = icon,
            )
        } else {
            idle(press)
        }
    }
}

/** 第一下之后多久没再点就变回去 */
internal const val ARMED_MS = 2_000L

/** 按钮刚变成第二道的这一小会儿不算数 */
internal const val SETTLE_MS = 300L
