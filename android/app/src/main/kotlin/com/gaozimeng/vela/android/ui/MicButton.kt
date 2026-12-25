package com.gaozimeng.vela.android.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.changedToUpIgnoreConsumed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.motion
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState
import com.gaozimeng.vela.android.voice.TALK_HOLD_MS
import com.gaozimeng.vela.android.voice.TalkFinger
import com.gaozimeng.vela.android.voice.TalkSession

/**
 * 麦克风那一粒:空闲时圆里一枚话筒,听的时候拉成长条、换成声纹条。两种用法:
 *
 * - **点一下**(按住不到 [TALK_HOLD_MS]):听写写进输入框,再点一下停,改了再发。读屏点两下走这条。
 * - **按住**:松开发出;往上滑过 [SLIDE] 再松开是取消,往左滑过 [SLIDE] 锁住、手可以拿开。
 *
 * 这里只把手指的事报给 [TalkSession](按下、移动、抬起、被收走),什么时候开麦、发不发、等多久都归它。
 * 手指落下起这根指头归它:移动全部吃掉,列表滚动与页面拖回去抢不走。
 * 首次用要 RECORD_AUDIO 权限:按住时只弹系统的权限框,给了也要重新按;点一下的给了就开始听。
 * 问过一次没给就不再弹,从 [onPermissionDenied] 出一句人话。
 */
@Composable
internal fun DictationCircle(
    dictation: DictationController,
    talk: TalkSession,
    filled: Boolean,
    /** 此刻点一下算不算数(听写刚停下的那一小会儿不算) */
    enabled: Boolean,
    /** 按下开听了 */
    onListen: () -> Unit,
    onToggle: () -> Unit,
    onPermissionDenied: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    var asked by remember { mutableStateOf(false) }
    var startOnGrant by remember { mutableStateOf(false) }
    val permissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            asked = true
            if (!granted) {
                onPermissionDenied()
            } else if (startOnGrant) {
                onToggle()
            }
        }
    val state by dictation.state.collectAsStateWithLifecycle()
    val listening = state is DictationState.Listening

    fun granted() = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun ask(thenStart: Boolean) {
        startOnGrant = thenStart
        if (!asked) permissionLauncher.launch(Manifest.permission.RECORD_AUDIO) else onPermissionDenied()
    }

    val currentEnabled by rememberUpdatedState(enabled)
    val finger by rememberUpdatedState(
        TalkFinger(
            askToStart = { ask(thenStart = true) },
            askPermission = { ask(thenStart = false) },
            opened = onListen,
            stopped = onListen,
        ),
    )

    var pressed by remember { mutableStateOf(false) }
    val alpha by animateFloatAsState(if (pressed) PRESSED_ALPHA else 1f, motion(DesignTokens.Motion.microInteraction), label = "micAlpha")
    var coordinates by remember { mutableStateOf<LayoutCoordinates?>(null) }

    Box(
        modifier
            .sizeIn(minWidth = TouchTarget, minHeight = TouchTarget)
            .graphicsLayer { this.alpha = alpha }
            // 左滑锁定从屏幕右沿附近起手,别让系统的返回手势接走
            .systemGestureExclusion()
            .onPlaced { coordinates = it }
            .semantics(mergeDescendants = true) {
                role = Role.Button
                contentDescription = if (listening) "停止听写" else MIC_DESCRIPTION
                onClick {
                    if (currentEnabled) {
                        talk.press(granted(), tapAllowed = true, finger)
                        talk.release(heldMillis = 0)
                    }
                    true
                }
            }
            .pointerInput(talk) {
                awaitEachGesture {
                    val down = awaitFirstDown()
                    down.consume()
                    pressed = true
                    // 长条一拉开、面板一出来这个节点就挪了,位移要按窗口里的位置量
                    fun inWindow(local: Offset) = coordinates?.takeIf { it.isAttached }?.localToWindow(local) ?: local
                    val origin = inWindow(down.position)
                    talk.press(granted(), currentEnabled, finger)
                    var lifted = false
                    try {
                        lifted = track(down, origin, ::inWindow, talk)
                    } finally {
                        pressed = false
                        if (!lifted) talk.lost()
                    }
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        ComposerCircle(filled = filled, listening = listening) {
            if (listening) {
                VoiceBars(level = (state as DictationState.Listening).level, modifier = Modifier.testTagVoiceBars())
            } else {
                Icon(
                    imageVector = MaterialSymbols.Mic,
                    contentDescription = null,
                    tint = if (filled) VelaColors.backdrop else VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                )
            }
        }
    }
}

/** 跟着这根手指直到抬起。回假 = 手势被系统收走了 */
private suspend fun AwaitPointerEventScope.track(
    down: PointerInputChange,
    origin: Offset,
    inWindow: (Offset) -> Offset,
    talk: TalkSession,
): Boolean {
    val slide = SLIDE.toPx()
    while (true) {
        val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: return false
        if (change.changedToUpIgnoreConsumed()) {
            // 系统收走手势时给的抬起是已经被吃掉的
            if (change.isConsumed) return false
            change.consume()
            talk.release(heldMillis = change.uptimeMillis - down.uptimeMillis)
            return true
        }
        change.consume()
        val moved = inWindow(change.position) - origin
        val lock = -moved.x > slide && -moved.x > -moved.y
        talk.move(cancel = !lock && -moved.y > slide, lock = lock)
    }
}

private const val MIC_DESCRIPTION = "听写。点两下写进输入框,改了再发;按住说话,松开直接发出"

/** 上滑取消、左滑锁定要滑过这么远 */
private val SLIDE = TouchTarget + DesignTokens.Spacing.xl.dp
