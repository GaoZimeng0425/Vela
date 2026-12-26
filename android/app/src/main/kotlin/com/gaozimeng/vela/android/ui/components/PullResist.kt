package com.gaozimeng.vela.android.ui.components

import androidx.compose.animation.core.animate
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** 拖不走的面板往下拉:有阻力地跟一点,松手弹回。内容要滚时滚到顶再往下拉也一样 */
@Stable
private class Pull(
    private val scope: CoroutineScope,
) : NestedScrollConnection {
    /** 手指往下走了多远(px);画出来的量要过一遍 [rubber] */
    var raw by mutableFloatStateOf(0f)
        private set

    var touched = false
        private set

    private var run: Job? = null

    fun hold() {
        touched = true
        run?.cancel()
    }

    fun letGo() {
        touched = false
        if (raw <= 0f) return
        run?.cancel()
        run = scope.launch { animate(raw, 0f, animationSpec = velaSpatial()) { value, _ -> raw = value.coerceAtLeast(0f) } }
    }

    fun pull(pixelsDown: Float) {
        if (touched) raw = (raw + pixelsDown).coerceAtLeast(0f)
    }

    override fun onPreScroll(
        available: Offset,
        source: NestedScrollSource,
    ): Offset {
        // 往回推:先把拉下来的收回去,再滚内容
        if (!touched || source != NestedScrollSource.UserInput || available.y >= 0f || raw <= 0f) return Offset.Zero
        val used = maxOf(available.y, -raw)
        pull(used)
        return Offset(0f, used)
    }

    override fun onPostScroll(
        consumed: Offset,
        available: Offset,
        source: NestedScrollSource,
    ): Offset {
        if (!touched || source != NestedScrollSource.UserInput || available.y <= 0f) return Offset.Zero
        pull(available.y)
        return Offset(0f, available.y)
    }

    override suspend fun onPreFling(available: Velocity): Velocity = if (raw > 0f) available else Velocity.Zero
}

@Composable
internal fun Modifier.pullResist(): Modifier {
    val scope = rememberCoroutineScope()
    val pull = remember { Pull(scope) }
    return graphicsLayer { translationY = rubber(pull.raw, MAX_PULL.dp.toPx()) }
        .watchFinger(
            onDown = {
                val springing = pull.raw > 0f
                pull.hold()
                springing
            },
            onUp = { pull.letGo() },
        ).nestedScroll(pull)
        .pointerInput(pull) {
            detectVerticalDragGestures { change, dragged ->
                change.consume()
                pull.pull(dragged)
            }
        }
}

/** 最多拉下这么多(dp) */
private const val MAX_PULL = 48
