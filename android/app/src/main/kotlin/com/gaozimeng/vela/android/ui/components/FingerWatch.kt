package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChangeIgnoreConsumed
import androidx.compose.ui.input.pointer.util.VelocityTracker

/**
 * 旁听一个手势从按下到离手,不管里面是谁在认它(列表、按钮、空白):内容半路没了(列表换成空状态)也听得到离手。
 * [onDown] 返回 true 说明这一下只是按住正在走的东西:抬手不算点中底下的按钮。[onUp] 拿到手离开时往下的速度。
 */
@Composable
internal fun Modifier.watchFinger(
    onDown: () -> Boolean,
    onUp: (velocityDown: Float) -> Unit,
): Modifier {
    val down by rememberUpdatedState(onDown)
    val up by rememberUpdatedState(onUp)
    return pointerInput(Unit) {
        awaitEachGesture {
            val first = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            val swallow = down()
            if (swallow) first.consume()
            val tracker = VelocityTracker()
            // 面板跟着手走时,局部坐标里手是不动的:速度按每一步挪的量累起来算
            var travelled = Offset.Zero
            tracker.addPosition(first.uptimeMillis, travelled)
            try {
                do {
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    event.changes.firstOrNull { it.pressed || it.changedToUp() }?.let {
                        travelled += it.positionChangeIgnoreConsumed()
                        tracker.addPosition(it.uptimeMillis, travelled)
                    }
                    if (swallow) event.changes.filter { it.changedToUp() }.forEach { it.consume() }
                } while (event.changes.any { it.pressed })
            } finally {
                up(tracker.calculateVelocity().y)
            }
        }
    }
}

/** 越拖越沉:手走了 [raw],东西只挪这么多,到不了 [limit] */
internal fun rubber(
    raw: Float,
    limit: Float,
): Float = if (raw <= 0f || limit <= 0f) 0f else limit * (1f - 1f / (raw * RUBBER_GIVE / limit + 1f))

private const val RUBBER_GIVE = 0.55f
